#!/usr/bin/env node
import {
  createControlPlaneBackup,
  readBackupKeyFile,
  restoreControlPlaneBackup,
  verifyControlPlaneBackup,
} from './backup.js';

function parse(argv) {
  const [command, ...tokens] = argv;
  const values = {};
  for (let index = 0; index < tokens.length; index += 1) {
    const token = tokens[index];
    if (token === '--confirm-isolated') {
      if (values.confirmIsolated) throw Object.assign(new Error('duplicate_argument'), { code: 'duplicate_argument' });
      values.confirmIsolated = true;
      continue;
    }
    if (!['--database', '--media', '--bundle', '--target'].includes(token) || index + 1 >= tokens.length) {
      throw Object.assign(new Error('invalid_argument'), { code: 'invalid_argument' });
    }
    const name = token.slice(2);
    if (values[name] !== undefined) throw Object.assign(new Error('duplicate_argument'), { code: 'duplicate_argument' });
    values[name] = tokens[index + 1];
    index += 1;
  }
  return { command, values };
}

function exactKeys(values, expected) {
  const actual = Object.keys(values).sort();
  const wanted = [...expected].sort();
  if (JSON.stringify(actual) !== JSON.stringify(wanted)) {
    throw Object.assign(new Error('invalid_argument_set'), { code: 'invalid_argument_set' });
  }
}

async function main() {
  const { command, values } = parse(process.argv.slice(2));
  if (!['create', 'verify', 'restore'].includes(command)) {
    throw Object.assign(new Error('invalid_command'), { code: 'invalid_command' });
  }
  if (command === 'create') exactKeys(values, ['database', 'media', 'bundle']);
  if (command === 'verify') exactKeys(values, ['bundle']);
  if (command === 'restore') exactKeys(values, ['bundle', 'target', 'confirmIsolated']);
  let authenticationKey;
  let masterKey;
  let tokenPepper;
  let result;
  try {
    authenticationKey = readBackupKeyFile(
      process.env.MELLON_V2_BACKUP_AUTH_KEY_FILE,
      'backup_authentication_key_file',
    );
    masterKey = readBackupKeyFile(
      process.env.MELLON_V2_MASTER_KEY_FILE,
      'backup_master_key_file',
    );
    tokenPepper = readBackupKeyFile(
      process.env.MELLON_V2_TOKEN_PEPPER_FILE,
      'backup_token_pepper_file',
      { minimumBytes: 16, maximumBytes: 4096 },
    );
    if (command === 'create') {
      result = await createControlPlaneBackup({
        databasePath: values.database,
        mediaRoot: values.media,
        backupRoot: values.bundle,
        authenticationKey,
        masterKey,
        tokenPepper,
      });
    } else if (command === 'verify') {
      result = verifyControlPlaneBackup({
        backupRoot: values.bundle, authenticationKey, masterKey, tokenPepper,
      });
    } else if (command === 'restore') {
      result = restoreControlPlaneBackup({
        backupRoot: values.bundle,
        restoreRoot: values.target,
        authenticationKey,
        masterKey,
        tokenPepper,
        isolated: values.confirmIsolated,
      });
    }
  } finally {
    authenticationKey?.fill(0);
    masterKey?.fill(0);
    tokenPepper?.fill(0);
  }
  process.stdout.write(`${JSON.stringify(result)}\n`);
}

main().catch((error) => {
  process.stderr.write(`${JSON.stringify({ status: 'failed', errorCategory: error.code || 'backup_operation_failed' })}\n`);
  process.exitCode = 1;
});
