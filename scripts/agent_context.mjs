#!/usr/bin/env node

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const REPO_ROOT = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  '..',
);
export const NODE_ROOT = 'docs/agent/nodes';
export const INDEX_PATH = 'docs/agent/INDEX.md';
export const GRAPH_PATH = 'docs/agent/graph.json';
export const CASES_PATH = 'docs/agent/context-cases.json';
export const AUDIENCE_POLICY_PATH = 'docs/agent/audience-policy.json';
export const ROUTER_PATH = 'AGENTS.md';
export const ROUTER_BUDGET_BYTES = 16 * 1024;
export const HARD_EDGES = ['requires', 'governed_by', 'derived_from'];
export const EDGE_GROUPS = [
  ...HARD_EDGES,
  'related',
  'tested_by',
  'supersedes',
  'conflicts_with',
];

const STOP_WORDS = new Set([
  'a',
  'an',
  'and',
  'app',
  'are',
  'as',
  'at',
  'be',
  'by',
  'chat',
  'change',
  'do',
  'for',
  'from',
  'help',
  'how',
  'i',
  'in',
  'into',
  'is',
  'it',
  'make',
  'mellon',
  'of',
  'on',
  'or',
  'please',
  'repository',
  'task',
  'that',
  'the',
  'this',
  'to',
  'update',
  'want',
  'with',
]);
const DIRECT_SCORE_THRESHOLD = 28;
const CANDIDATE_SCORE_THRESHOLD = 12;
const RELATED_SCORE_THRESHOLD = 18;
const MAX_DIRECT_PER_QUERY = 4;
const MAX_CANDIDATE_PER_QUERY = 2;
const NOISY_DIRECT_LIMIT = 3;
const LARGE_HARD_CLOSURE_LIMIT = 8;
const BROAD_PATH_MATCH_LIMIT = 50;
const AUDIENCE_ID_PATTERN = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/;

function posixPath(value) {
  return value.split(path.sep).join('/');
}

function stableEntityId(entity) {
  return typeof entity.id === 'string' && entity.id !== ''
    ? entity.id
    : entity.source;
}

function compareEntities(left, right) {
  return stableEntityId(left).localeCompare(stableEntityId(right));
}

function relativePath(absolutePath) {
  return posixPath(path.relative(REPO_ROOT, absolutePath));
}

function normalizeRepoPath(value) {
  const normalized = posixPath(value.trim()).replace(/^\.\//, '');
  if (
    normalized === '' ||
    path.posix.isAbsolute(normalized) ||
    normalized === '..' ||
    normalized.startsWith('../')
  ) {
    throw new Error(`Expected a repository-relative path, got "${value}"`);
  }
  return path.posix.normalize(normalized);
}

function walkFiles(relativeRoot, predicate) {
  const absoluteRoot = path.join(REPO_ROOT, relativeRoot);
  if (!fs.existsSync(absoluteRoot)) return [];
  const result = [];
  const visit = (directory) => {
    const entries = fs
      .readdirSync(directory, { withFileTypes: true })
      .sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      const absolute = path.join(directory, entry.name);
      if (entry.isDirectory()) {
        visit(absolute);
      } else if (entry.isFile() && predicate(absolute)) {
        result.push(relativePath(absolute));
      }
    }
  };
  visit(absoluteRoot);
  return result.sort();
}

function parseFrontmatter(text, source) {
  const match = text.match(/^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)([\s\S]*)$/);
  if (!match) {
    throw new Error(`${source}: missing Markdown frontmatter`);
  }
  return { frontmatter: match[1], body: match[2] };
}

function parseSkillFrontmatter(frontmatter, source) {
  const values = {};
  for (const line of frontmatter.split(/\r?\n/)) {
    if (line.trim() === '' || line.trimStart().startsWith('#')) continue;
    const match = line.match(/^([A-Za-z0-9_-]+):\s*(.*)$/);
    if (!match) {
      throw new Error(
        `${source}: skill frontmatter must contain one-line scalar fields`,
      );
    }
    let value = match[2].trim();
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }
    values[match[1]] = value;
  }
  return values;
}

function normalizeStringArray(value) {
  if (value === undefined) return [];
  return Array.isArray(value) ? value : [];
}

function normalizeEdges(edges = {}) {
  return Object.fromEntries(
    EDGE_GROUPS.map((group) => [
      group,
      [...normalizeStringArray(edges[group])].sort(),
    ]),
  );
}

function normalizeMatch(match = {}) {
  return {
    phrases: [...normalizeStringArray(match.phrases)].sort(),
    paths: [...normalizeStringArray(match.paths)].sort(),
    symbols: [...normalizeStringArray(match.symbols)].sort(),
  };
}

function normalizeEvidence(evidence = {}) {
  return {
    code: [...normalizeStringArray(evidence.code)].sort(),
    tests: [...normalizeStringArray(evidence.tests)].sort(),
    docs: [...normalizeStringArray(evidence.docs)].sort(),
  };
}

function loadNode(source, diagnostics) {
  const absolute = path.join(REPO_ROOT, source);
  try {
    const text = fs.readFileSync(absolute, 'utf8');
    const parsed = parseFrontmatter(text, source);
    let metadata;
    try {
      metadata = JSON.parse(parsed.frontmatter);
    } catch (error) {
      throw new Error(`${source}: invalid JSON frontmatter: ${error.message}`);
    }
    return {
      ...metadata,
      raw_metadata: metadata,
      entity_type: 'node',
      source,
      body: parsed.body.trim(),
      match: normalizeMatch(metadata.match),
      edges: normalizeEdges(metadata.edges),
      evidence: normalizeEvidence(metadata.evidence),
    };
  } catch (error) {
    diagnostics.errors.push(error.message);
    return null;
  }
}

function loadSkill(source, diagnostics, audience) {
  const absolute = path.join(REPO_ROOT, source);
  try {
    const text = fs.readFileSync(absolute, 'utf8');
    const parsed = parseFrontmatter(text, source);
    const metadata = parseSkillFrontmatter(parsed.frontmatter, source);
    const name = metadata.name?.trim();
    const description = metadata.description?.trim();
    if (!name || !description) {
      throw new Error(`${source}: skill requires name and description`);
    }
    return {
      schema_version: 1,
      id: `skill:${name}`,
      name,
      title: name,
      kind: 'skill',
      summary: description,
      description,
      entity_type: 'skill',
      source,
      body: parsed.body.trim(),
      match: {
        phrases: [name.replaceAll('-', ' ')],
        paths: [source],
        symbols: [],
      },
      edges: normalizeEdges(),
      evidence: normalizeEvidence(),
      volatility: 'durable',
      audience,
    };
  } catch (error) {
    diagnostics.errors.push(error.message);
    return null;
  }
}

function loadAudiencePolicy(diagnostics) {
  const fallback = {
    schema_version: null,
    default_audience: '',
    allowed_node_audiences: [],
    generated_artifact_audience: '',
    skill_audience: '',
  };
  const absolute = path.join(REPO_ROOT, AUDIENCE_POLICY_PATH);
  try {
    const parsed = JSON.parse(fs.readFileSync(absolute, 'utf8'));
    if (!isRecord(parsed)) {
      throw new Error('expected a JSON object');
    }
    return parsed;
  } catch (error) {
    diagnostics.errors.push(
      `${AUDIENCE_POLICY_PATH}: invalid audience policy JSON: ${error.message}`,
    );
    return fallback;
  }
}

export function loadRepository() {
  const diagnostics = { errors: [], warnings: [] };
  const audiencePolicy = loadAudiencePolicy(diagnostics);
  const nodeSources = walkFiles(NODE_ROOT, (file) => file.endsWith('.md'));
  const skillSources = walkFiles(
    '.agents/skills',
    (file) => path.basename(file) === 'SKILL.md',
  );
  const nodes = nodeSources
    .map((source) => loadNode(source, diagnostics))
    .filter(Boolean);
  const skills = skillSources
    .map((source) =>
      loadSkill(source, diagnostics, audiencePolicy.skill_audience),
    )
    .filter(Boolean);
  const entities = [...nodes, ...skills].sort(compareEntities);
  return {
    nodes,
    skills,
    entities,
    byId: new Map(
      entities
        .filter((entity) => typeof entity.id === 'string' && entity.id !== '')
        .map((entity) => [entity.id, entity]),
    ),
    audiencePolicy,
    diagnostics,
  };
}

function normalizeText(value) {
  return String(value ?? '')
    .toLowerCase()
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .replace(/[^a-z0-9_./:+-]+/g, ' ')
    .trim()
    .replace(/\s+/g, ' ');
}

function tokens(value) {
  return [
    ...new Set(
      normalizeText(value)
        .split(' ')
        .map((token) => token.replace(/^[./:+-]+|[./:+-]+$/g, ''))
        .filter(
          (token) =>
            token.length >= 2 && !STOP_WORDS.has(token) && !/^\d+$/.test(token),
        ),
    ),
  ];
}

function overlapCount(left, right) {
  const rightSet = new Set(right);
  return left.filter((token) => rightSet.has(token)).length;
}

export function globToRegExp(pattern) {
  let result = '^';
  for (let index = 0; index < pattern.length; index += 1) {
    const character = pattern[index];
    if (character === '*') {
      if (pattern[index + 1] === '*') {
        index += 1;
        if (pattern[index + 1] === '/') {
          index += 1;
          result += '(?:.*/)?';
        } else {
          result += '.*';
        }
      } else {
        result += '[^/]*';
      }
    } else if (character === '?') {
      result += '[^/]';
    } else {
      result += character.replace(/[|\\{}()[\]^$+?.]/g, '\\$&');
    }
  }
  result += '$';
  return new RegExp(result);
}

export function pathMatches(pattern, candidate) {
  return globToRegExp(posixPath(pattern)).test(posixPath(candidate));
}

function patternSpecificity(pattern) {
  return Math.min(20, pattern.replace(/[*?]/g, '').length / 4);
}

function routingDocumentTokens(entity) {
  return tokens(
    [
      entity.title,
      entity.summary,
      ...entity.match.phrases,
      ...entity.match.symbols,
    ].join(' '),
  );
}

function genericQueryTokens(repository, query) {
  const generic = new Set();
  const threshold = Math.max(4, Math.ceil(repository.entities.length * 0.3));
  for (const token of tokens(query)) {
    const owners = repository.entities.filter((entity) =>
      routingDocumentTokens(entity).includes(token),
    ).length;
    if (owners >= threshold) generic.add(token);
  }
  return generic;
}

function scoreEntity(entity, query, suppliedPaths, ignoredTokens = new Set()) {
  const normalizedQuery = normalizeText(query);
  const queryTokens = tokens(query).filter((token) => !ignoredTokens.has(token));
  const signals = [];
  let score = 0;
  let strong = false;

  if (entity.entity_type === 'skill') {
    const skillPhrase = normalizeText(entity.name.replaceAll('-', ' '));
    if (normalizedQuery.includes(skillPhrase)) {
      score += 72;
      strong = true;
      signals.push(`skill-name:${entity.name}`);
    }
  }

  const triggerTokenHits = new Set();
  for (const phrase of entity.match.phrases) {
    const normalizedPhrase = normalizeText(phrase);
    const phraseTokens = tokens(phrase).filter(
      (token) => !ignoredTokens.has(token),
    );
    if (
      normalizedPhrase.length >= 3 &&
      normalizedQuery.includes(normalizedPhrase)
    ) {
      score += 68 + Math.min(16, phraseTokens.length * 3);
      strong = true;
      signals.push(`exact-phrase:${phrase}`);
    } else if (phraseTokens.length >= 2) {
      const phraseHits = overlapCount(queryTokens, phraseTokens);
      const coverage = phraseHits / phraseTokens.length;
      if (phraseHits >= 2 && coverage >= 0.75) {
        score += 34 + phraseHits * 5;
        strong = true;
        signals.push(`phrase-coverage:${phrase}:${coverage.toFixed(2)}`);
      } else if (phraseHits >= 2 && coverage >= 0.5) {
        score += phraseHits * 6;
        signals.push(`partial-phrase:${phrase}:${coverage.toFixed(2)}`);
      }
    }
    for (const token of phraseTokens) {
      if (queryTokens.includes(token)) triggerTokenHits.add(token);
    }
  }
  if (triggerTokenHits.size > 0) {
    score += Math.min(18, triggerTokenHits.size * 4);
    signals.push(`trigger-tokens:${[...triggerTokenHits].sort().join(',')}`);
  }

  for (const symbol of entity.match.symbols) {
    const normalizedSymbol = normalizeText(symbol);
    if (
      normalizedSymbol.length >= 3 &&
      normalizedQuery.includes(normalizedSymbol)
    ) {
      score += 86;
      strong = true;
      signals.push(`exact-symbol:${symbol}`);
    } else {
      const symbolOverlap = overlapCount(
        queryTokens,
        tokens(symbol).filter((token) => !ignoredTokens.has(token)),
      );
      if (symbolOverlap > 0) {
        score += symbolOverlap * 12;
        signals.push(`symbol-tokens:${symbol}`);
      }
    }
  }

  for (const suppliedPath of suppliedPaths) {
    if (suppliedPath === entity.source) {
      score += 240;
      strong = true;
      signals.push(`exact-source:${suppliedPath}`);
    }
    let bestOwnership = null;
    for (const pattern of entity.match.paths) {
      if (pathMatches(pattern, suppliedPath)) {
        const value = 160 + patternSpecificity(pattern);
        if (!bestOwnership || value > bestOwnership.value) {
          bestOwnership = { pattern, value };
        }
      }
    }
    if (bestOwnership) {
      score += bestOwnership.value;
      strong = true;
      signals.push(`ownership-path:${bestOwnership.pattern}`);
    }
    if (entity.entity_type === 'node') {
      let bestEvidence = null;
      for (const group of ['code', 'tests', 'docs']) {
        for (const pattern of entity.evidence[group]) {
          if (pathMatches(pattern, suppliedPath)) {
            const value = 72 + patternSpecificity(pattern);
            if (!bestEvidence || value > bestEvidence.value) {
              bestEvidence = { group, pattern, value };
            }
          }
        }
      }
      if (bestEvidence) {
        score += bestEvidence.value;
        signals.push(
          `supporting-evidence:${bestEvidence.group}:${bestEvidence.pattern}`,
        );
      }
    } else {
      const skillRoot = path.posix.dirname(entity.source);
      if (suppliedPath.startsWith(`${skillRoot}/`)) {
        score += 200;
        strong = true;
        signals.push(`skill-path:${skillRoot}`);
      }
    }
  }

  const titleHits = overlapCount(queryTokens, tokens(entity.title));
  const summaryHits = overlapCount(queryTokens, tokens(entity.summary));
  const bodyHits = overlapCount(queryTokens, tokens(entity.body));
  score += titleHits * 6;
  score += summaryHits * 3;
  score += Math.min(3, bodyHits * 0.5);
  if (titleHits > 0) signals.push(`title-tokens:${titleHits}`);
  if (summaryHits > 0) signals.push(`summary-tokens:${summaryHits}`);
  if (bodyHits > 0) signals.push(`body-tokens:${Math.min(6, bodyHits)}`);
  if (ignoredTokens.size > 0) {
    signals.push(`ignored-generic:${[...ignoredTokens].sort().join(',')}`);
  }

  const routingHits = overlapCount(
    queryTokens,
    routingDocumentTokens(entity).filter(
      (token) => !ignoredTokens.has(token),
    ),
  );
  return {
    score,
    signals: [...new Set(signals)].sort(),
    strong,
    routing_hits: routingHits,
  };
}

function reasonKey(reason) {
  return [
    reason.type,
    reason.from ?? '',
    reason.edge ?? '',
    reason.query_index ?? '',
    reason.origin_type ?? '',
  ].join('\u0000');
}

function addSelection(selections, entity, reason) {
  const id = stableEntityId(entity);
  const current = selections.get(id) ?? { entity, reasons: [] };
  if (!current.reasons.some((item) => reasonKey(item) === reasonKey(reason))) {
    current.reasons.push(reason);
  }
  selections.set(id, current);
}

function followHardEdges(repository, selections, seeds) {
  const queue = [...seeds];
  const expanded = new Set();
  while (queue.length > 0) {
    const seed = queue.shift();
    const sourceId = seed.id;
    const expansionKey =
      `${sourceId}\u0000${seed.query_index}\u0000${seed.origin_type}`;
    if (expanded.has(expansionKey)) continue;
    expanded.add(expansionKey);
    const source = repository.byId.get(sourceId);
    if (!source) continue;
    for (const edge of HARD_EDGES) {
      for (const targetId of source.edges[edge]) {
        const target = repository.byId.get(targetId);
        if (!target) continue;
        addSelection(selections, target, {
          type: edge.toUpperCase(),
          from: sourceId,
          edge,
          query: seed.query,
          query_index: seed.query_index,
          origin_type: seed.origin_type,
        });
        queue.push({ ...seed, id: targetId });
      }
    }
  }
}

const REASON_ORDER = new Map([
  ['DIRECT', 0],
  ['CANDIDATE', 1],
  ['REQUIRES', 2],
  ['GOVERNED_BY', 3],
  ['DERIVED_FROM', 4],
  ['RELATED', 5],
]);

function serializeSelection(selection) {
  const reasons = [...selection.reasons].sort((left, right) => {
    const queryOrder = (left.query_index ?? 999) - (right.query_index ?? 999);
    if (queryOrder !== 0) return queryOrder;
    const typeOrder =
      (REASON_ORDER.get(left.type) ?? 99) -
      (REASON_ORDER.get(right.type) ?? 99);
    if (typeOrder !== 0) return typeOrder;
    return `${left.from ?? ''}:${left.edge ?? ''}`.localeCompare(
      `${right.from ?? ''}:${right.edge ?? ''}`,
    );
  });
  const matchedQueries = [
    ...new Map(
      reasons
        .filter((reason) => Number.isInteger(reason.query_index))
        .map((reason) => [
          reason.query_index,
          { index: reason.query_index, query: reason.query },
        ]),
    ).values(),
  ].sort((left, right) => left.index - right.index);
  const reasonTypes = new Set(reasons.map((reason) => reason.type));
  const requiredByDirect = reasons.some(
    (reason) =>
      HARD_EDGES.includes(reason.edge) && reason.origin_type === 'DIRECT',
  );
  const selectionClass = reasonTypes.has('DIRECT')
    ? 'DIRECT'
    : requiredByDirect
      ? 'HARD_DEPENDENCY'
      : reasonTypes.has('CANDIDATE')
        ? 'CANDIDATE'
        : reasonTypes.has('RELATED')
          ? 'RELATED'
          : 'HARD_DEPENDENCY';
  return {
    id: stableEntityId(selection.entity),
    source: selection.entity.source,
    kind: selection.entity.kind,
    summary: selection.entity.summary,
    audience: selection.entity.audience,
    selection_class: selectionClass,
    matched_queries: matchedQueries,
    reasons,
  };
}

function normalizeQueries(queryOrQueries) {
  const queries = Array.isArray(queryOrQueries)
    ? queryOrQueries
    : [queryOrQueries];
  if (
    queries.length === 0 ||
    queries.some((query) => typeof query !== 'string' || query.trim() === '')
  ) {
    throw new Error('pack requires at least one non-empty --query');
  }
  return queries.map((query) => query.trim());
}

export function buildPack(repository, queryOrQueries, suppliedPaths = []) {
  const queries = normalizeQueries(queryOrQueries);
  const paths = suppliedPaths.map(normalizeRepoPath);
  const selections = new Map();
  const scoresByQuery = [];
  const roots = [];

  for (const [queryIndex, query] of queries.entries()) {
    const ignoredTokens = genericQueryTokens(repository, query);
    const scores = new Map(
      repository.entities.map((entity) => [
        stableEntityId(entity),
        scoreEntity(entity, query, paths, ignoredTokens),
      ]),
    );
    scoresByQuery.push(scores);
    const ranked = repository.entities
      .map((entity) => ({ entity, ...scores.get(stableEntityId(entity)) }))
      .sort(
        (left, right) =>
          right.score - left.score || compareEntities(left.entity, right.entity),
      );
    const direct = ranked
      .filter(
        (candidate) =>
          candidate.strong && candidate.score >= DIRECT_SCORE_THRESHOLD,
      )
      .slice(0, MAX_DIRECT_PER_QUERY);
    const directIds = new Set(direct.map((candidate) => candidate.entity.id));
    const candidates = ranked
      .filter(
        (candidate) =>
          !directIds.has(candidate.entity.id) &&
          candidate.score >= CANDIDATE_SCORE_THRESHOLD &&
          candidate.routing_hits >= 2,
      )
      .slice(0, MAX_CANDIDATE_PER_QUERY);

    for (const [type, entries] of [
      ['DIRECT', direct],
      ['CANDIDATE', candidates],
    ]) {
      for (const candidate of entries) {
        addSelection(selections, candidate.entity, {
          type,
          query,
          query_index: queryIndex,
          score: Number(candidate.score.toFixed(2)),
          signals: candidate.signals,
        });
        roots.push({
          id: stableEntityId(candidate.entity),
          query,
          query_index: queryIndex,
          origin_type: type,
        });
      }
    }
  }
  followHardEdges(repository, selections, roots);

  let addedRelated = true;
  while (addedRelated) {
    addedRelated = false;
    const selectedSnapshot = [...selections.values()];
    for (const selection of selectedSnapshot) {
      for (const targetId of selection.entity.edges.related) {
        const target = repository.byId.get(targetId);
        if (!target || selections.has(targetId)) continue;
        for (const [queryIndex, query] of queries.entries()) {
          const targetScore = scoresByQuery[queryIndex].get(targetId);
          if (
            !targetScore ||
            targetScore.score < RELATED_SCORE_THRESHOLD ||
            targetScore.routing_hits < 2
          ) {
            continue;
          }
          addSelection(selections, target, {
            type: 'RELATED',
            from: stableEntityId(selection.entity),
            edge: 'related',
            query,
            query_index: queryIndex,
            score: Number(targetScore.score.toFixed(2)),
            signals: targetScore.signals,
          });
          followHardEdges(repository, selections, [{
            id: targetId,
            query,
            query_index: queryIndex,
            origin_type: 'RELATED',
          }]);
          addedRelated = true;
          break;
        }
      }
    }
  }

  const selected = [...selections.values()]
    .sort((left, right) => compareEntities(left.entity, right.entity))
    .map(serializeSelection);
  return {
    queries,
    paths,
    has_direct: selected.some((item) => item.selection_class === 'DIRECT'),
    selected,
  };
}

function renderPackText(pack) {
  if (pack.selected.length === 0) {
    return [
      'No context node matched.',
      `Search ${INDEX_PATH} and ${NODE_ROOT}/, then rerun pack with narrower independent --query terms and likely --path values.`,
    ].join('\n');
  }
  const lines = ['Selected context:'];
  for (const item of pack.selected) {
    const reasons = item.reasons
      .map((reason) => {
        const query = Number.isInteger(reason.query_index)
          ? ` q${reason.query_index + 1}`
          : '';
        const score = Number.isFinite(reason.score)
          ? ` score=${reason.score}`
          : '';
        const from = reason.from ? ` from ${reason.from}` : '';
        return `${reason.type}${query}${from}${score}`;
      })
      .join(', ');
    lines.push(`- ${item.id} [${item.selection_class}; ${reasons}]`);
    lines.push(`  source: ${item.source}`);
    lines.push(`  summary: ${item.summary}`);
    const routingReasons = item.reasons.filter(
      (reason) => Array.isArray(reason.signals) && reason.signals.length > 0,
    );
    if (routingReasons.length > 0) {
      lines.push(
        `  signals: ${routingReasons
          .map(
            (reason) =>
              `q${reason.query_index + 1}=${reason.signals.join('|')}`,
          )
          .join('; ')}`,
      );
    }
  }
  lines.push('');
  if (!pack.has_direct) {
    lines.push(
      `No DIRECT owner matched. Treat this as low-confidence discovery; search ${INDEX_PATH}, nearby node bodies, code, tests, and authoritative docs before acting.`,
    );
    lines.push('');
  }
  lines.push(
    'Read every DIRECT non-skill source and every hard dependency introduced by a DIRECT match completely; use every required skill. CANDIDATE and RELATED branches are optional review candidates, but follow their hard dependencies if you use them.',
  );
  return lines.join('\n');
}

function repositoryFiles() {
  const result = spawnSync(
    'git',
    ['ls-files', '--cached', '--others', '--exclude-standard', '-z'],
    {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    },
  );
  if (result.status !== 0) return [];
  return result.stdout
    .split('\0')
    .filter(Boolean)
    .map(posixPath)
    .sort();
}

function changedPaths() {
  const commands = [
    ['diff', '--name-only', '-z'],
    ['diff', '--cached', '--name-only', '-z'],
    ['ls-files', '--others', '--exclude-standard', '-z'],
  ];
  const result = new Set();
  for (const args of commands) {
    const command = spawnSync('git', args, {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    if (command.status !== 0) {
      throw new Error(`git ${args.join(' ')} failed: ${command.stderr.trim()}`);
    }
    for (const item of command.stdout.split('\0').filter(Boolean)) {
      result.add(normalizeRepoPath(item));
    }
  }
  return [...result].sort();
}

function entityAffectedByPath(entity, candidate) {
  if (candidate === entity.source) return true;
  if (entity.entity_type === 'skill') {
    return candidate.startsWith(`${path.posix.dirname(entity.source)}/`);
  }
  const patterns = [
    ...entity.match.paths,
    ...entity.evidence.code,
    ...entity.evidence.tests,
    ...entity.evidence.docs,
  ];
  return patterns.some((pattern) => pathMatches(pattern, candidate));
}

export function buildImpact(repository, suppliedPaths) {
  const paths = [...new Set(suppliedPaths.map(normalizeRepoPath))].sort();
  const unowned_paths = paths.filter(
    (candidate) =>
      !repository.entities.some((entity) =>
        entityAffectedByPath(entity, candidate),
      ),
  );
  const direct = repository.entities
    .filter((entity) =>
      paths.some((candidate) => entityAffectedByPath(entity, candidate)),
    )
    .sort((left, right) => left.id.localeCompare(right.id));
  const directIds = new Set(direct.map((entity) => entity.id));

  const reverse = new Map();
  for (const node of repository.nodes) {
    for (const edge of HARD_EDGES) {
      for (const target of node.edges[edge]) {
        const entries = reverse.get(target) ?? [];
        entries.push({ id: node.id, edge });
        reverse.set(target, entries);
      }
    }
  }
  for (const entries of reverse.values()) {
    entries.sort(
      (left, right) =>
        left.id.localeCompare(right.id) || left.edge.localeCompare(right.edge),
    );
  }

  const dependents = new Map();
  const queue = direct.map((entity) => entity.id);
  const traversed = new Set(queue);
  while (queue.length > 0) {
    const target = queue.shift();
    for (const dependency of reverse.get(target) ?? []) {
      if (!directIds.has(dependency.id) && !dependents.has(dependency.id)) {
        dependents.set(dependency.id, {
          id: dependency.id,
          source: repository.byId.get(dependency.id)?.source,
          via: target,
          edge: dependency.edge,
        });
      }
      if (!traversed.has(dependency.id)) {
        traversed.add(dependency.id);
        queue.push(dependency.id);
      }
    }
  }

  const affectedIds = new Set([...directIds, ...dependents.keys()]);
  const related = new Set();
  for (const node of repository.nodes) {
    for (const target of node.edges.related) {
      if (affectedIds.has(node.id) && !affectedIds.has(target)) related.add(target);
      if (affectedIds.has(target) && !affectedIds.has(node.id)) related.add(node.id);
    }
  }

  return {
    paths,
    unowned_paths,
    direct: direct.map((entity) => ({
      id: entity.id,
      source: entity.source,
      summary: entity.summary,
    })),
    dependents: [...dependents.values()].sort((left, right) =>
      left.id.localeCompare(right.id),
    ),
    related_review: [...related].sort(),
  };
}

function renderImpactText(impact) {
  const lines = [`Changed paths: ${impact.paths.length}`];
  lines.push('Paths with no context owner or evidence relationship:');
  lines.push(
    impact.unowned_paths.length > 0
      ? impact.unowned_paths.map((item) => `- ${item}`).join('\n')
      : '- none',
  );
  lines.push('Directly affected context:');
  if (impact.direct.length === 0) lines.push('- none');
  for (const item of impact.direct) {
    lines.push(`- ${item.id} (${item.source})`);
  }
  lines.push('Reverse hard dependents:');
  if (impact.dependents.length === 0) lines.push('- none');
  for (const item of impact.dependents) {
    lines.push(
      `- ${item.id} (${item.edge.toUpperCase()} -> ${item.via}) (${item.source})`,
    );
  }
  lines.push('Related review candidates:');
  lines.push(
    impact.related_review.length > 0
      ? impact.related_review.map((id) => `- ${id}`).join('\n')
      : '- none',
  );
  return lines.join('\n');
}

function machineNode(node) {
  return {
    id: node.id,
    title: node.title,
    kind: node.kind,
    summary: node.summary,
    source: node.source,
    match: node.match,
    edges: node.edges,
    evidence: node.evidence,
    audience: node.audience,
    volatility: node.volatility,
  };
}

function machineSkill(skill) {
  return {
    id: skill.id,
    name: skill.name,
    description: skill.description,
    source: skill.source,
    audience: skill.audience,
  };
}

export function renderGraph(repository) {
  return `${JSON.stringify(
    {
      schema_version: 1,
      warning:
        'GENERATED FILE: DO NOT EDIT. Run node scripts/agent_context.mjs index.',
      generated_by: 'node scripts/agent_context.mjs index',
      hard_edge_types: HARD_EDGES,
      audience_policy: {
        source: AUDIENCE_POLICY_PATH,
        default_audience: repository.audiencePolicy.default_audience,
        allowed_node_audiences:
          repository.audiencePolicy.allowed_node_audiences,
        generated_artifact_audience:
          repository.audiencePolicy.generated_artifact_audience,
        skill_audience: repository.audiencePolicy.skill_audience,
      },
      nodes: [...repository.nodes]
        .sort(compareEntities)
        .map(machineNode),
      skills: [...repository.skills]
        .sort(compareEntities)
        .map(machineSkill),
    },
    null,
    2,
  )}\n`;
}

export function renderIndex(repository) {
  const lines = [
    '<!-- GENERATED FILE: DO NOT EDIT. Run `node scripts/agent_context.mjs index`. -->',
    '',
    '# Agent context index',
    '',
    'Retrieve the minimum task context with:',
    '',
    '```sh',
    'node scripts/agent_context.mjs pack --query "<surface>" --query "<operation or domain>" --path <likely/file>',
    '```',
    '',
    `Audience policy: \`${AUDIENCE_POLICY_PATH}\`. Generated metadata audience: \`${repository.audiencePolicy.generated_artifact_audience}\`.`,
    '',
    '## Nodes',
    '',
    '| ID | Kind | Audience | Summary | Source |',
    '| --- | --- | --- | --- | --- |',
  ];
  for (const node of [...repository.nodes].sort(compareEntities)) {
    lines.push(
      `| \`${node.id ?? ''}\` | ${node.kind ?? ''} | \`${node.audience ?? ''}\` | ${String(node.summary ?? '').replaceAll('|', '\\|')} | [source](../../${node.source}) |`,
    );
  }
  lines.push('', '## Project skills', '');
  lines.push(
    '| ID | Audience | Description | Source |',
    '| --- | --- | --- | --- |',
  );
  for (const skill of [...repository.skills].sort(compareEntities)) {
    lines.push(
      `| \`${skill.id}\` | \`${skill.audience}\` | ${String(skill.description ?? '').replaceAll('|', '\\|')} | [source](../../${skill.source}) |`,
    );
  }
  lines.push('');
  return lines.join('\n');
}

export function writeIndex(repository) {
  fs.mkdirSync(path.dirname(path.join(REPO_ROOT, INDEX_PATH)), {
    recursive: true,
  });
  fs.writeFileSync(path.join(REPO_ROOT, INDEX_PATH), renderIndex(repository));
  fs.writeFileSync(path.join(REPO_ROOT, GRAPH_PATH), renderGraph(repository));
}

function validateString(metadata, field, source, errors) {
  if (typeof metadata[field] !== 'string' || metadata[field].trim() === '') {
    errors.push(`${source}: missing or empty string field "${field}"`);
  }
}

function validateStringArray(value, label, errors) {
  if (
    !Array.isArray(value) ||
    value.some((item) => typeof item !== 'string' || item.trim() === '')
  ) {
    errors.push(`${label}: expected an array of non-empty strings`);
  }
}

function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function validateAudiencePolicy(policy, errors) {
  if (policy.schema_version !== 1) {
    errors.push(
      `${AUDIENCE_POLICY_PATH}: unsupported schema_version ${policy.schema_version}`,
    );
  }
  for (const field of [
    'default_audience',
    'generated_artifact_audience',
    'skill_audience',
  ]) {
    validateString(policy, field, AUDIENCE_POLICY_PATH, errors);
    if (
      typeof policy[field] === 'string' &&
      !AUDIENCE_ID_PATTERN.test(policy[field])
    ) {
      errors.push(
        `${AUDIENCE_POLICY_PATH}: invalid opaque audience id "${policy[field]}"`,
      );
    }
  }
  validateStringArray(
    policy.allowed_node_audiences,
    `${AUDIENCE_POLICY_PATH}: allowed_node_audiences`,
    errors,
  );
  if (Array.isArray(policy.allowed_node_audiences)) {
    for (const audience of policy.allowed_node_audiences) {
      if (
        typeof audience === 'string' &&
        !AUDIENCE_ID_PATTERN.test(audience)
      ) {
        errors.push(
          `${AUDIENCE_POLICY_PATH}: invalid opaque audience id "${audience}"`,
        );
      }
    }
    for (const field of [
      'default_audience',
      'generated_artifact_audience',
      'skill_audience',
    ]) {
      if (
        typeof policy[field] === 'string' &&
        !policy.allowed_node_audiences.includes(policy[field])
      ) {
        errors.push(
          `${AUDIENCE_POLICY_PATH}: ${field} "${policy[field]}" is not allowed`,
        );
      }
    }
  }
}

function validatePathPattern(value, label, errors) {
  if (typeof value !== 'string' || value.trim() === '') return;
  if (value.includes('\\')) {
    errors.push(`${label}: path patterns must use POSIX "/" separators`);
    return;
  }
  try {
    const normalized = normalizeRepoPath(value);
    if (normalized !== value) {
      errors.push(`${label}: path pattern must be normalized as "${normalized}"`);
    }
  } catch (error) {
    errors.push(`${label}: ${error.message}`);
  }
}

function validateNode(node, audiencePolicy, errors) {
  const raw = node.raw_metadata ?? {};
  if (node.schema_version !== 1) {
    errors.push(`${node.source}: unsupported schema_version ${node.schema_version}`);
  }
  for (const field of [
    'id',
    'title',
    'kind',
    'summary',
    'audience',
    'volatility',
  ]) {
    validateString(node, field, node.source, errors);
  }
  if (!/^[a-z][a-z0-9]*(?:[.-][a-z0-9]+)*$/.test(node.id ?? '')) {
    errors.push(`${node.source}: invalid node id "${node.id}"`);
  }
  if (
    typeof node.audience === 'string' &&
    !AUDIENCE_ID_PATTERN.test(node.audience)
  ) {
    errors.push(`${node.source}: invalid opaque audience id "${node.audience}"`);
  }
  if (
    Array.isArray(audiencePolicy.allowed_node_audiences) &&
    typeof node.audience === 'string' &&
    !audiencePolicy.allowed_node_audiences.includes(node.audience)
  ) {
    errors.push(
      `${node.source}: audience "${node.audience}" is not allowed by ${AUDIENCE_POLICY_PATH}`,
    );
  }
  if (!node.body) errors.push(`${node.source}: node body is empty`);
  if (!isRecord(raw.match)) {
    errors.push(`${node.source}: missing or invalid object field "match"`);
  }
  if (!isRecord(raw.edges)) {
    errors.push(`${node.source}: missing or invalid object field "edges"`);
  }
  if (!isRecord(raw.evidence)) {
    errors.push(`${node.source}: missing or invalid object field "evidence"`);
  }
  if (
    node.match.phrases.length === 0 &&
    node.match.paths.length === 0 &&
    node.match.symbols.length === 0
  ) {
    errors.push(`${node.source}: node has no phrase, path, or symbol trigger`);
  }
  for (const group of ['phrases', 'paths', 'symbols']) {
    validateStringArray(
      raw.match?.[group],
      `${node.source}: match.${group}`,
      errors,
    );
  }
  for (const group of EDGE_GROUPS) {
    if (raw.edges?.[group] !== undefined) {
      validateStringArray(
        raw.edges[group],
        `${node.source}: edges.${group}`,
        errors,
      );
    }
  }
  for (const group of ['code', 'tests', 'docs']) {
    validateStringArray(
      raw.evidence?.[group],
      `${node.source}: evidence.${group}`,
      errors,
    );
  }
  for (const [group, values] of [
    ['match.paths', node.match.paths],
    ['evidence.code', node.evidence.code],
    ['evidence.tests', node.evidence.tests],
    ['evidence.docs', node.evidence.docs],
  ]) {
    for (const [index, value] of values.entries()) {
      validatePathPattern(
        value,
        `${node.source}: ${group}[${index}]`,
        errors,
      );
    }
  }
}

function hardEdgeCycles(repository) {
  const visiting = new Set();
  const visited = new Set();
  const stack = [];
  const cycles = [];
  const visit = (id) => {
    if (visited.has(id)) return;
    if (visiting.has(id)) {
      const start = stack.indexOf(id);
      cycles.push([...stack.slice(start), id]);
      return;
    }
    visiting.add(id);
    stack.push(id);
    const node = repository.byId.get(id);
    if (node?.entity_type === 'node') {
      for (const edge of HARD_EDGES) {
        for (const target of node.edges[edge]) {
          if (repository.byId.get(target)?.entity_type === 'node') visit(target);
        }
      }
    }
    stack.pop();
    visiting.delete(id);
    visited.add(id);
  };
  for (const node of repository.nodes) visit(node.id);
  return cycles;
}

function validateCases(repository, errors) {
  const absolute = path.join(REPO_ROOT, CASES_PATH);
  let cases;
  try {
    cases = JSON.parse(fs.readFileSync(absolute, 'utf8'));
  } catch (error) {
    errors.push(`${CASES_PATH}: invalid context-cases JSON: ${error.message}`);
    return;
  }
  if (!Array.isArray(cases)) {
    errors.push(`${CASES_PATH}: expected a JSON array`);
    return;
  }
  const names = new Set();
  for (const [index, item] of cases.entries()) {
    const label = `${CASES_PATH}[${index}]`;
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      errors.push(`${label}: expected an object`);
      continue;
    }
    if (typeof item.name !== 'string' || item.name.trim() === '') {
      errors.push(`${label}: missing name`);
    } else if (names.has(item.name)) {
      errors.push(`${label}: duplicate case name "${item.name}"`);
    } else {
      names.add(item.name);
    }
    const hasQuery = typeof item.query === 'string' && item.query.trim() !== '';
    const hasQueries =
      Array.isArray(item.queries) &&
      item.queries.length > 0 &&
      item.queries.every(
        (query) => typeof query === 'string' && query.trim() !== '',
      );
    if (hasQuery === hasQueries) {
      errors.push(
        `${label}: provide exactly one of non-empty "query" or "queries"`,
      );
      continue;
    }
    const arrayFields = [
      'paths',
      'must_include',
      'must_include_direct',
      'must_include_candidate',
      'must_not_include',
    ];
    let invalidArrays = false;
    const normalized = {};
    for (const field of arrayFields) {
      const value = item[field] ?? [];
      validateStringArray(value, `${label}.${field}`, errors);
      if (!Array.isArray(value)) invalidArrays = true;
      normalized[field] = Array.isArray(value) ? value : [];
    }
    for (const field of ['max_direct', 'max_hard_closure']) {
      if (
        item[field] !== undefined &&
        (!Number.isInteger(item[field]) || item[field] < 0)
      ) {
        errors.push(`${label}.${field}: expected a non-negative integer`);
      }
    }
    if (invalidArrays) continue;
    let pack;
    try {
      pack = buildPack(
        repository,
        hasQuery ? item.query : item.queries,
        normalized.paths,
      );
    } catch (error) {
      errors.push(`${label}: routing failed: ${error.message}`);
      continue;
    }
    const selected = new Set(pack.selected.map((entry) => entry.id));
    const direct = new Set(
      pack.selected
        .filter((entry) => entry.selection_class === 'DIRECT')
        .map((entry) => entry.id),
    );
    const candidates = new Set(
      pack.selected
        .filter((entry) => entry.selection_class === 'CANDIDATE')
        .map((entry) => entry.id),
    );
    const hardClosure = pack.selected.filter(
      (entry) => entry.selection_class === 'HARD_DEPENDENCY',
    ).length;
    for (const id of normalized.must_include) {
      if (!selected.has(id)) {
        errors.push(`${label}: routing case missed must_include "${id}"`);
      }
    }
    for (const id of normalized.must_include_direct) {
      if (!direct.has(id)) {
        errors.push(
          `${label}: routing case missed must_include_direct "${id}"`,
        );
      }
    }
    for (const id of normalized.must_include_candidate) {
      if (!candidates.has(id)) {
        errors.push(
          `${label}: routing case missed must_include_candidate "${id}"`,
        );
      }
    }
    for (const id of normalized.must_not_include) {
      if (selected.has(id)) {
        errors.push(`${label}: routing case hit must_not_include "${id}"`);
      }
    }
    if (Number.isInteger(item.max_direct) && direct.size > item.max_direct) {
      errors.push(
        `${label}: selected ${direct.size} DIRECT entries, max_direct is ${item.max_direct}`,
      );
    }
    if (
      Number.isInteger(item.max_hard_closure) &&
      hardClosure > item.max_hard_closure
    ) {
      errors.push(
        `${label}: selected ${hardClosure} hard-only dependencies, max_hard_closure is ${item.max_hard_closure}`,
      );
    }
  }
}

function validateMirrors(repository, errors) {
  const mirrorRoot = path.join(REPO_ROOT, '.claude/skills');
  if (!fs.existsSync(mirrorRoot)) return;
  const mirrorSkills = walkFiles(
    '.claude/skills',
    (file) => path.basename(file) === 'SKILL.md',
  );
  if (mirrorSkills.length === 0) return;
  const primaryByName = new Map(
    repository.skills.map((skill) => [skill.name, skill.source]),
  );
  const mirrorByName = new Map();
  for (const source of mirrorSkills) {
    try {
      const parsed = parseFrontmatter(
        fs.readFileSync(path.join(REPO_ROOT, source), 'utf8'),
        source,
      );
      const metadata = parseSkillFrontmatter(parsed.frontmatter, source);
      mirrorByName.set(metadata.name, source);
    } catch (error) {
      errors.push(error.message);
    }
  }
  const allNames = new Set([...primaryByName.keys(), ...mirrorByName.keys()]);
  for (const name of [...allNames].sort()) {
    const primary = primaryByName.get(name);
    const mirror = mirrorByName.get(name);
    if (!primary || !mirror) {
      errors.push(
        `skill mirror mismatch for "${name}": expected both .agents/skills and .claude/skills copies`,
      );
      continue;
    }
    const primaryText = fs.readFileSync(path.join(REPO_ROOT, primary));
    const mirrorText = fs.readFileSync(path.join(REPO_ROOT, mirror));
    if (!primaryText.equals(mirrorText)) {
      errors.push(`skill mirror mismatch for "${name}": SKILL.md files differ`);
    }
  }
}

function broadOwnershipFindings(repository, files = repositoryFiles()) {
  const findings = [];
  for (const node of repository.nodes) {
    for (const pattern of node.match.paths) {
      const firstWildcard = pattern.search(/[*?]/);
      if (firstWildcard === -1) continue;
      const staticPrefix = pattern.slice(0, firstWildcard).replace(/\/+$/, '');
      const prefixSegments = staticPrefix.split('/').filter(Boolean).length;
      const matchCount = files.filter((candidate) =>
        pathMatches(pattern, candidate),
      ).length;
      const reasons = [];
      if (prefixSegments < 2) reasons.push('fewer than two fixed path segments');
      if (matchCount > BROAD_PATH_MATCH_LIMIT) {
        reasons.push(
          `matches ${matchCount} files (review limit ${BROAD_PATH_MATCH_LIMIT})`,
        );
      }
      if (reasons.length > 0) {
        findings.push({
          id: node.id,
          source: node.source,
          pattern,
          match_count: matchCount,
          reasons,
        });
      }
    }
  }
  return findings.sort(
    (left, right) =>
      left.id.localeCompare(right.id) ||
      left.pattern.localeCompare(right.pattern),
  );
}

export function runCheck(repository) {
  const errors = [...repository.diagnostics.errors];
  const warnings = [...repository.diagnostics.warnings];
  validateAudiencePolicy(repository.audiencePolicy, errors);
  const ids = new Map();
  for (const node of repository.nodes) {
    validateNode(node, repository.audiencePolicy, errors);
    const prior = ids.get(node.id);
    if (prior) {
      errors.push(`${node.source}: duplicate id "${node.id}" also in ${prior}`);
    } else {
      ids.set(node.id, node.source);
    }
  }
  for (const skill of repository.skills) {
    const prior = ids.get(skill.id);
    if (prior) {
      errors.push(`${skill.source}: duplicate id "${skill.id}" also in ${prior}`);
    } else {
      ids.set(skill.id, skill.source);
    }
    if (!/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(skill.name)) {
      errors.push(`${skill.source}: invalid skill name "${skill.name}"`);
    }
    if (!skill.body) errors.push(`${skill.source}: skill body is empty`);
    if (
      skill.audience !== repository.audiencePolicy.skill_audience ||
      !AUDIENCE_ID_PATTERN.test(skill.audience ?? '')
    ) {
      errors.push(
        `${skill.source}: skill audience must be "${repository.audiencePolicy.skill_audience}"`,
      );
    }
  }

  for (const node of repository.nodes) {
    for (const group of EDGE_GROUPS) {
      for (const target of node.edges[group]) {
        if (target === node.id) {
          errors.push(`${node.source}: self-edge in edges.${group}`);
        } else if (!repository.byId.has(target)) {
          errors.push(
            `${node.source}: edges.${group} targets missing "${target}"`,
          );
        }
      }
    }
  }
  for (const cycle of hardEdgeCycles(repository)) {
    errors.push(`hard-edge cycle: ${cycle.join(' -> ')}`);
  }

  const expectedIndex = renderIndex(repository);
  const expectedGraph = renderGraph(repository);
  for (const [source, expected] of [
    [INDEX_PATH, expectedIndex],
    [GRAPH_PATH, expectedGraph],
  ]) {
    const absolute = path.join(REPO_ROOT, source);
    if (!fs.existsSync(absolute) || fs.readFileSync(absolute, 'utf8') !== expected) {
      errors.push(
        `${source}: generated artifact is stale; run node scripts/agent_context.mjs index`,
      );
    }
  }

  validateCases(repository, errors);
  validateMirrors(repository, errors);

  const router = path.join(REPO_ROOT, ROUTER_PATH);
  if (!fs.existsSync(router)) {
    errors.push(`${ROUTER_PATH}: missing root router`);
  } else {
    const bytes = fs.statSync(router).size;
    if (bytes > ROUTER_BUDGET_BYTES) {
      errors.push(
        `${ROUTER_PATH}: ${bytes} bytes exceeds ${ROUTER_BUDGET_BYTES}-byte router budget`,
      );
    }
  }

  const files = repositoryFiles();
  for (const node of repository.nodes) {
    const patterns = [
      ...node.match.paths,
      ...node.evidence.code,
      ...node.evidence.tests,
      ...node.evidence.docs,
    ];
    for (const pattern of [...new Set(patterns)].sort()) {
      if (!files.some((candidate) => pathMatches(pattern, candidate))) {
        warnings.push(
          `${node.source}: path pattern "${pattern}" matches no tracked or untracked file`,
        );
      }
    }
  }
  for (const finding of broadOwnershipFindings(repository, files)) {
    warnings.push(
      `${finding.source}: ownership path "${finding.pattern}" is broad (${finding.reasons.join('; ')}); narrow it or document why it owns the whole surface`,
    );
  }

  return {
    ok: errors.length === 0,
    errors: [...new Set(errors)].sort(),
    warnings: [...new Set(warnings)].sort(),
    node_count: repository.nodes.length,
    skill_count: repository.skills.length,
    router_bytes: fs.existsSync(router) ? fs.statSync(router).size : null,
  };
}

function renderCheckText(result) {
  const lines = [];
  for (const warning of result.warnings) lines.push(`WARN ${warning}`);
  for (const error of result.errors) lines.push(`ERROR ${error}`);
  lines.push(
    result.ok
      ? `OK ${result.node_count} nodes, ${result.skill_count} skills, router ${result.router_bytes} bytes`
      : `FAILED ${result.errors.length} error(s), ${result.warnings.length} warning(s)`,
  );
  return lines.join('\n');
}

export function buildAudit(repository) {
  const incoming = new Map(repository.entities.map((entity) => [entity.id, []]));
  for (const node of repository.nodes) {
    for (const edge of EDGE_GROUPS) {
      for (const target of node.edges[edge]) {
        const entries = incoming.get(target) ?? [];
        entries.push({ from: node.id, edge });
        incoming.set(target, entries);
      }
    }
  }
  const isolated_nodes = repository.nodes
    .filter((node) => {
      const outgoing = EDGE_GROUPS.some((edge) => node.edges[edge].length > 0);
      return !outgoing && (incoming.get(node.id)?.length ?? 0) === 0;
    })
    .map((node) => node.id)
    .sort();
  const high_fan_in = repository.entities
    .map((entity) => ({
      id: entity.id,
      incoming: (incoming.get(entity.id) ?? []).length,
      sources: (incoming.get(entity.id) ?? [])
        .map((entry) => `${entry.from}:${entry.edge}`)
        .sort(),
    }))
    .filter((entry) => entry.incoming >= 3)
    .sort(
      (left, right) =>
        right.incoming - left.incoming || left.id.localeCompare(right.id),
    );
  const phrases = new Map();
  for (const node of repository.nodes) {
    for (const phrase of node.match.phrases) {
      const normalized = normalizeText(phrase);
      const owners = phrases.get(normalized) ?? [];
      owners.push(node.id);
      phrases.set(normalized, owners);
    }
  }
  const duplicate_phrases = [...phrases.entries()]
    .filter(([, owners]) => new Set(owners).size > 1)
    .map(([phrase, owners]) => ({
      phrase,
      owners: [...new Set(owners)].sort(),
    }))
    .sort((left, right) => left.phrase.localeCompare(right.phrase));

  const oversized_hard_closures = [];
  for (const node of [...repository.nodes].sort(compareEntities)) {
    const closure = new Set();
    const queue = [node.id];
    while (queue.length > 0) {
      const source = repository.byId.get(queue.shift());
      if (!source) continue;
      for (const edge of HARD_EDGES) {
        for (const target of source.edges[edge]) {
          if (closure.has(target)) continue;
          closure.add(target);
          queue.push(target);
        }
      }
    }
    if (closure.size > LARGE_HARD_CLOSURE_LIMIT) {
      oversized_hard_closures.push({
        id: node.id,
        dependency_count: closure.size,
        dependencies: [...closure].sort(),
        review_limit: LARGE_HARD_CLOSURE_LIMIT,
      });
    }
  }

  const weak_or_noisy_candidates = [];
  for (const node of [...repository.nodes].sort(compareEntities)) {
    const representativeQuery = node.match.phrases[0];
    if (!representativeQuery) continue;
    const pack = buildPack(repository, representativeQuery, []);
    const own = pack.selected.find((entry) => entry.id === node.id);
    const directCount = pack.selected.filter(
      (entry) => entry.selection_class === 'DIRECT',
    ).length;
    const findings = [];
    if (own?.selection_class !== 'DIRECT') {
      findings.push(
        own ? `self classified ${own.selection_class}` : 'self not selected',
      );
    }
    if (directCount > NOISY_DIRECT_LIMIT) {
      findings.push(
        `${directCount} DIRECT matches (review limit ${NOISY_DIRECT_LIMIT})`,
      );
    }
    if (findings.length > 0) {
      weak_or_noisy_candidates.push({
        id: node.id,
        query: representativeQuery,
        direct_count: directCount,
        findings,
      });
    }
  }

  return {
    isolated_nodes,
    high_fan_in,
    duplicate_phrases,
    broad_ownership_paths: broadOwnershipFindings(repository),
    oversized_hard_closures,
    weak_or_noisy_candidates,
  };
}

function renderAuditText(audit) {
  const lines = ['Context graph audit (review candidates only):'];
  lines.push('Isolated non-skill nodes:');
  lines.push(
    audit.isolated_nodes.length
      ? audit.isolated_nodes.map((id) => `- ${id}`).join('\n')
      : '- none',
  );
  lines.push('High fan-in nodes (3+ incoming edges):');
  lines.push(
    audit.high_fan_in.length
      ? audit.high_fan_in
          .map((item) => `- ${item.id}: ${item.incoming}`)
          .join('\n')
      : '- none',
  );
  lines.push('Duplicate normalized trigger phrases:');
  lines.push(
    audit.duplicate_phrases.length
      ? audit.duplicate_phrases
          .map((item) => `- "${item.phrase}": ${item.owners.join(', ')}`)
          .join('\n')
      : '- none',
  );
  lines.push('Broad ownership path patterns:');
  lines.push(
    audit.broad_ownership_paths.length
      ? audit.broad_ownership_paths
          .map(
            (item) =>
              `- ${item.id} ${item.pattern}: ${item.reasons.join('; ')}`,
          )
          .join('\n')
      : '- none',
  );
  lines.push(
    `Oversized hard closures (more than ${LARGE_HARD_CLOSURE_LIMIT} dependencies):`,
  );
  lines.push(
    audit.oversized_hard_closures.length
      ? audit.oversized_hard_closures
          .map((item) => `- ${item.id}: ${item.dependency_count}`)
          .join('\n')
      : '- none',
  );
  lines.push('Weak or noisy representative routing candidates:');
  lines.push(
    audit.weak_or_noisy_candidates.length
      ? audit.weak_or_noisy_candidates
          .map((item) => `- ${item.id}: ${item.findings.join('; ')}`)
          .join('\n')
      : '- none',
  );
  return lines.join('\n');
}

function parseArguments(argv) {
  const args = [...argv];
  const command = args.shift();
  const options = { paths: [], json: false, changed: false, queries: [] };
  while (args.length > 0) {
    const argument = args.shift();
    if (argument === '--json') {
      options.json = true;
    } else if (argument === '--changed') {
      options.changed = true;
    } else if (argument === '--query') {
      if (args.length === 0) throw new Error('--query requires a value');
      options.queries.push(args.shift());
    } else if (argument === '--path') {
      if (args.length === 0) throw new Error('--path requires a value');
      options.paths.push(args.shift());
    } else {
      throw new Error(`Unknown argument "${argument}"`);
    }
  }
  return { command, options };
}

function usage() {
  return [
    'Usage:',
    '  node scripts/agent_context.mjs pack --query "<task terms>" [--query "<independent concern>"] [--path <file>] [--json]',
    '  node scripts/agent_context.mjs impact [--changed] [--path <file>] [--json]',
    '  node scripts/agent_context.mjs index',
    '  node scripts/agent_context.mjs check',
    '  node scripts/agent_context.mjs audit [--json]',
  ].join('\n');
}

export function main(argv = process.argv.slice(2)) {
  try {
    const { command, options } = parseArguments(argv);
    if (!command) {
      process.stderr.write(`${usage()}\n`);
      return 1;
    }
    const repository = loadRepository();
    if (command !== 'check' && repository.diagnostics.errors.length > 0) {
      throw new Error(repository.diagnostics.errors.join('\n'));
    }

    if (command === 'pack') {
      if (options.queries.length === 0) {
        throw new Error('pack requires at least one --query');
      }
      const pack = buildPack(repository, options.queries, options.paths);
      process.stdout.write(
        options.json ? `${JSON.stringify(pack, null, 2)}\n` : `${renderPackText(pack)}\n`,
      );
      return 0;
    }

    if (command === 'impact') {
      const paths = [...options.paths];
      if (options.changed) paths.push(...changedPaths());
      if (paths.length === 0) {
        throw new Error('impact requires at least one --path or --changed');
      }
      const impact = buildImpact(repository, paths);
      process.stdout.write(
        options.json
          ? `${JSON.stringify(impact, null, 2)}\n`
          : `${renderImpactText(impact)}\n`,
      );
      return 0;
    }

    if (command === 'index') {
      writeIndex(repository);
      process.stdout.write(
        `Generated ${INDEX_PATH} and ${GRAPH_PATH} from ${repository.nodes.length} nodes and ${repository.skills.length} skills.\n`,
      );
      return 0;
    }

    if (command === 'check') {
      const result = runCheck(repository);
      process.stdout.write(`${renderCheckText(result)}\n`);
      return result.ok ? 0 : 1;
    }

    if (command === 'audit') {
      const audit = buildAudit(repository);
      process.stdout.write(
        options.json
          ? `${JSON.stringify(audit, null, 2)}\n`
          : `${renderAuditText(audit)}\n`,
      );
      return 0;
    }

    throw new Error(`Unknown command "${command}"\n${usage()}`);
  } catch (error) {
    process.stderr.write(`ERROR ${error.message}\n`);
    return 1;
  }
}

if (
  process.argv[1] &&
  path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  process.exitCode = main();
}
