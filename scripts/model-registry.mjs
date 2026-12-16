#!/usr/bin/env node
// Model registry helper for Superpowers multi-harness orchestration.
// Zero external dependencies (built-in Node modules only).
//
// Commands:
//   model-registry.mjs --check [--skip-auth]
//   model-registry.mjs peers <exclude-harness>
//   model-registry.mjs route <profile> [--self <agy|claude|codex>] [--format json|tsv]
//   model-registry.mjs plan-worker <harness[@account]> <tier-or-model> [options]
//   model-registry.mjs plan-peer <harness[@account]> [options]

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const TIERS = ['fast', 'standard', 'deep', 'review'];
const INFER_TIER_ORDER = ['deep', 'standard', 'fast', 'review'];
const KNOWN_HARNESSES = ['agy', 'claude', 'codex'];
const EFFORT_ORDER = ['none', 'low', 'medium', 'high', 'xhigh', 'max'];
const VALID_EFFORTS = new Set(EFFORT_ORDER);

function die(message, code = 1) {
  process.stderr.write(`error: ${message}\n`);
  process.exit(code);
}

function getConfigPath() {
  if (process.env.SUPERPOWERS_MODELS_CONFIG) {
    return process.env.SUPERPOWERS_MODELS_CONFIG;
  }
  return path.resolve(__dirname, '..', 'config', 'models.json');
}

function expandHome(value) {
  if (typeof value !== 'string') return '';
  if (value === '~') return os.homedir();
  if (value.startsWith('~/')) return path.join(os.homedir(), value.slice(2));
  return value;
}

function validateModelContainer(container, label, errors) {
  if (!container.models || typeof container.models !== 'object' || Array.isArray(container.models)) {
    errors.push(`${label}.models must be an object`);
  } else {
    for (const tier of TIERS) {
      if (typeof container.models[tier] !== 'string' || !container.models[tier]) {
        errors.push(`${label}.models.${tier} must be a non-empty string`);
      }
    }
  }

  if (container.effort !== undefined) {
    if (!container.effort || typeof container.effort !== 'object' || Array.isArray(container.effort)) {
      errors.push(`${label}.effort must be an object`);
    } else {
      for (const [tier, val] of Object.entries(container.effort)) {
        if (!TIERS.includes(tier)) {
          errors.push(`${label}.effort contains unknown tier '${tier}'`);
        }
        if (typeof val !== 'string' || !VALID_EFFORTS.has(val)) {
          errors.push(`${label}.effort.${tier} invalid: ${JSON.stringify(val)} (expected one of: ${[...VALID_EFFORTS].join(', ')})`);
        }
      }
    }
  }

  if (container.fallback_models !== undefined) {
    if (!container.fallback_models || typeof container.fallback_models !== 'object' || Array.isArray(container.fallback_models)) {
      errors.push(`${label}.fallback_models must be an object`);
    } else {
      for (const [srcModel, targets] of Object.entries(container.fallback_models)) {
        if (!Array.isArray(targets) || targets.some((t) => typeof t !== 'string' || !t)) {
          errors.push(`${label}.fallback_models.${srcModel} must be an array of non-empty strings`);
        }
      }
    }
  }
}

function loadAndValidateConfig(configPath) {
  if (!fs.existsSync(configPath)) {
    die(`models config not found: ${configPath}`);
  }
  let config;
  try {
    config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
  } catch (err) {
    die(`invalid JSON in ${configPath}: ${err.message}`);
  }

  const errors = [];
  if (!config || typeof config !== 'object' || Array.isArray(config)) {
    errors.push('root must be a JSON object');
  } else {
    if (config.version !== 1) {
      errors.push(`unsupported version: ${JSON.stringify(config.version)} (expected 1)`);
    }
    if (!Array.isArray(config.fallback_order) || config.fallback_order.length === 0) {
      errors.push('fallback_order must be a non-empty array');
    } else {
      for (const item of config.fallback_order) {
        if (typeof item !== 'string' || !KNOWN_HARNESSES.includes(item)) {
          errors.push(`fallback_order contains unknown harness: ${JSON.stringify(item)}`);
        }
      }
    }

    if (!config.harnesses || typeof config.harnesses !== 'object' || Array.isArray(config.harnesses)) {
      errors.push('harnesses must be an object');
    } else {
      for (const h of KNOWN_HARNESSES) {
        const entry = config.harnesses[h];
        if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
          errors.push(`missing harness definition: ${h}`);
          continue;
        }
        if (typeof entry.cli !== 'string' || !entry.cli) {
          errors.push(`harnesses.${h}.cli must be a non-empty string`);
        }
        if (entry.native_subagent_models !== undefined) {
          if (!entry.native_subagent_models || typeof entry.native_subagent_models !== 'object' || Array.isArray(entry.native_subagent_models)) {
            errors.push(`harnesses.${h}.native_subagent_models must be an object`);
          } else {
            for (const tier of TIERS) {
              if (typeof entry.native_subagent_models[tier] !== 'string' || !entry.native_subagent_models[tier]) {
                errors.push(`harnesses.${h}.native_subagent_models.${tier} must be a non-empty string`);
              }
            }
          }
        }
        if (entry.accounts !== undefined) {
          if (!entry.accounts || typeof entry.accounts !== 'object' || Array.isArray(entry.accounts) || Object.keys(entry.accounts).length === 0) {
            errors.push(`harnesses.${h}.accounts must be a non-empty object`);
          } else {
            if (typeof entry.default_account !== 'string' || !entry.accounts[entry.default_account]) {
              errors.push(`harnesses.${h}.default_account must reference an existing account`);
            }
            if (entry.fallback_accounts !== undefined) {
              if (!Array.isArray(entry.fallback_accounts) || entry.fallback_accounts.length === 0) {
                errors.push(`harnesses.${h}.fallback_accounts must be a non-empty array`);
              } else {
                for (const acctName of entry.fallback_accounts) {
                  if (typeof acctName !== 'string' || !entry.accounts[acctName]) {
                    errors.push(`harnesses.${h}.fallback_accounts references unknown account: ${JSON.stringify(acctName)}`);
                  }
                }
              }
            }
            for (const [acctName, acct] of Object.entries(entry.accounts)) {
              if (!acct || typeof acct !== 'object' || Array.isArray(acct)) {
                errors.push(`harnesses.${h}.accounts.${acctName} must be an object`);
                continue;
              }
              validateModelContainer(acct, `harnesses.${h}.accounts.${acctName}`, errors);
            }
          }
        } else {
          validateModelContainer(entry, `harnesses.${h}`, errors);
        }
      }
    }

    if (!config.routing || typeof config.routing !== 'object' || Array.isArray(config.routing) || Object.keys(config.routing).length === 0) {
      errors.push('routing must be a non-empty object');
    } else {
      for (const [profile, rule] of Object.entries(config.routing)) {
        if (!rule || typeof rule !== 'object' || Array.isArray(rule)) {
          errors.push(`routing.${profile} must be an object`);
          continue;
        }
        if (rule.harness !== 'self' && !KNOWN_HARNESSES.includes(rule.harness)) {
          errors.push(`routing.${profile}.harness invalid: ${JSON.stringify(rule.harness)}`);
        }
        if (!TIERS.includes(rule.tier)) {
          errors.push(`routing.${profile}.tier invalid: ${JSON.stringify(rule.tier)}`);
        }
      }
    }
  }

  if (errors.length > 0) {
    die(`invalid models config (${configPath}):\n  - ${errors.join('\n  - ')}`);
  }
  return config;
}

function findExecutable(binName) {
  if (!binName) return null;
  if (binName.includes(path.sep)) {
    try {
      fs.accessSync(binName, fs.constants.X_OK);
      return binName;
    } catch {
      return null;
    }
  }
  const pathEnv = process.env.PATH || '';
  for (const dir of pathEnv.split(path.delimiter)) {
    if (!dir) continue;
    const candidate = path.join(dir, binName);
    try {
      const stat = fs.statSync(candidate);
      if (stat.isFile()) {
        fs.accessSync(candidate, fs.constants.X_OK);
        return candidate;
      }
    } catch {
      // keep searching
    }
  }
  return null;
}

function getAccountObject(harnessName, harnessEntry, accountName) {
  if (harnessEntry.accounts) {
    const resolvedName = accountName || harnessEntry.default_account;
    const acct = harnessEntry.accounts[resolvedName];
    if (!acct) {
      die(`unknown account '${resolvedName}' for harness '${harnessName}' (available: ${Object.keys(harnessEntry.accounts).join(', ')})`, 2);
    }
    const resolvedEnv = {};
    for (const [k, v] of Object.entries(acct.env || {})) {
      resolvedEnv[k] = expandHome(v);
    }
    return {
      account: resolvedName,
      env: resolvedEnv,
      models: acct.models,
      effort: acct.effort || {},
      fallback_models: acct.fallback_models || {},
    };
  }

  if (accountName && accountName !== 'default') {
    die(`harness '${harnessName}' does not support named accounts (got '${accountName}')`, 2);
  }

  return {
    account: 'default',
    env: {},
    models: harnessEntry.models,
    effort: harnessEntry.effort || {},
    fallback_models: harnessEntry.fallback_models || {},
  };
}

function resolveDefaultAccount(harnessName, harnessEntry, explicitAccount) {
  if (explicitAccount !== null && explicitAccount !== undefined) return explicitAccount;
  if (harnessName === 'claude' && process.env.SUPERPOWERS_CLAUDE_ACCOUNT) {
    return process.env.SUPERPOWERS_CLAUDE_ACCOUNT;
  }
  if (harnessEntry.accounts) return harnessEntry.default_account;
  return null;
}

function parseHarnessSpec(spec) {
  const atIdx = spec.indexOf('@');
  if (atIdx === -1) {
    return { harness: spec, inlineAccount: null };
  }
  const harness = spec.slice(0, atIdx);
  const inlineAccount = spec.slice(atIdx + 1);
  if (!harness || !inlineAccount) {
    die(`malformed harness@account spec '${spec}' (expected <harness> or <harness>@<account>)`, 2);
  }
  return { harness, inlineAccount };
}

function accountKnownModels(acctObj) {
  const known = new Set(Object.values(acctObj.models || {}));
  for (const [src, list] of Object.entries(acctObj.fallback_models || {})) {
    known.add(src);
    for (const m of list || []) known.add(m);
  }
  return known;
}

function validateExplicitModelForAccount(harnessName, harnessEntry, acctObj, modelName) {
  if (!harnessEntry.accounts) return;
  const currentKnown = accountKnownModels(acctObj);
  if (currentKnown.has(modelName)) return;

  // If the model is explicitly configured on a *different* account of this
  // harness (e.g., `fable` on `cc`) but absent on the requested account
  // (e.g., `standard`), reject it instead of letting the CLI fail later.
  for (const [otherName, otherAcct] of Object.entries(harnessEntry.accounts)) {
    if (otherName === acctObj.account) continue;
    const otherObj = getAccountObject(harnessName, harnessEntry, otherName);
    if (accountKnownModels(otherObj).has(modelName)) {
      die(
        `model '${modelName}' is not available on ${harnessName} account '${acctObj.account}' ` +
        `(available models: ${[...currentKnown].join(', ')}; '${modelName}' is configured on '${otherName}')`,
        2
      );
    }
  }
}

function inferTierFromModel(acctObj, modelName) {
  for (const tier of INFER_TIER_ORDER) {
    if (acctObj.models && acctObj.models[tier] === modelName) {
      return tier;
    }
  }
  return 'standard';
}

function walkFallbackModels(startModel, fallbackMap) {
  const result = [];
  const seen = new Set([startModel]);
  const queue = [...(fallbackMap[startModel] || [])];
  while (queue.length > 0) {
    const next = queue.shift();
    if (!next || seen.has(next)) continue;
    seen.add(next);
    result.push(next);
    for (const transitive of fallbackMap[next] || []) {
      if (!seen.has(transitive)) queue.push(transitive);
    }
  }
  return result;
}

function resolveModelEncodedEffort(harnessName, acctObj, baseModel, requestedEffort) {
  const match = baseModel.match(/^(.+)-(none|low|medium|high|xhigh|max)$/);
  if (!match) {
    process.stderr.write(
      `note: ${harnessName} model '${baseModel}' does not encode an effort suffix; keeping '${baseModel}' for --effort ${requestedEffort}\n`
    );
    return baseModel;
  }

  const prefix = match[1];
  const known = accountKnownModels(acctObj);
  const exactCandidate = `${prefix}-${requestedEffort}`;
  if (known.has(exactCandidate)) {
    return exactCandidate;
  }

  const availableLevels = EFFORT_ORDER.filter((lvl) => known.has(`${prefix}-${lvl}`));
  if (availableLevels.length === 0) {
    process.stderr.write(
      `note: ${harnessName} encodes effort in model name; no alternate variants for '${prefix}', keeping '${baseModel}' for --effort ${requestedEffort}\n`
    );
    return baseModel;
  }

  const reqIdx = EFFORT_ORDER.indexOf(requestedEffort);
  const minLvl = availableLevels[0];
  const maxLvl = availableLevels[availableLevels.length - 1];
  const minIdx = EFFORT_ORDER.indexOf(minLvl);
  const maxIdx = EFFORT_ORDER.indexOf(maxLvl);

  let chosen;
  let qualifier;
  if (reqIdx > maxIdx) {
    chosen = maxLvl;
    qualifier = 'highest';
  } else if (reqIdx < minIdx) {
    chosen = minLvl;
    qualifier = 'lowest';
  } else {
    chosen = availableLevels.reduce((best, lvl) => {
      const bestDist = Math.abs(EFFORT_ORDER.indexOf(best) - reqIdx);
      const curDist = Math.abs(EFFORT_ORDER.indexOf(lvl) - reqIdx);
      if (curDist < bestDist || (curDist === bestDist && EFFORT_ORDER.indexOf(lvl) > EFFORT_ORDER.indexOf(best))) {
        return lvl;
      }
      return best;
    }, availableLevels[0]);
    qualifier = 'nearest';
  }

  const resolved = `${prefix}-${chosen}`;
  process.stderr.write(
    `note: ${harnessName} encodes effort in model name; using ${qualifier} configured variant '${resolved}' for --effort ${requestedEffort}\n`
  );
  return resolved;
}

function appendAccountAttempts(attempts, seenKeys, opts) {
  const {
    harnessName,
    cli,
    acctObj,
    tierOrModel,
    isTier,
    fallbackTier,
    isPrimaryAccount,
    primaryReason,
    strictModel,
    noFallback,
    effortOverride = null,
  } = opts;

  const targetTier = isTier ? tierOrModel : fallbackTier;
  const hasExplicitEffort = Object.keys(acctObj.effort).length > 0;
  let primaryModel = (isPrimaryAccount && !isTier)
    ? tierOrModel
    : acctObj.models[targetTier];
  let primaryEffort = acctObj.effort[targetTier] || (hasExplicitEffort ? 'high' : '');

  if (effortOverride) {
    if (hasExplicitEffort) {
      primaryEffort = effortOverride;
    } else {
      primaryModel = resolveModelEncodedEffort(harnessName, acctObj, primaryModel, effortOverride);
      primaryEffort = '';
    }
  }

  const pushUnique = (model, effort, reason) => {
    const key = `${harnessName}|${acctObj.account}|${model}|${effort}`;
    if (seenKeys.has(key)) return;
    seenKeys.add(key);
    attempts.push({
      harness: harnessName,
      account: acctObj.account,
      cli,
      model,
      effort,
      claude_config_dir: acctObj.env.CLAUDE_CONFIG_DIR || '',
      env: acctObj.env,
      reason,
    });
  };

  pushUnique(primaryModel, primaryEffort, primaryReason);

  if (!noFallback && !strictModel) {
    for (const fbModel of walkFallbackModels(primaryModel, acctObj.fallback_models)) {
      const fbEffort = hasExplicitEffort
        ? (effortOverride || acctObj.effort.standard || 'high')
        : '';
      pushUnique(fbModel, fbEffort, 'model-fallback');
    }
  }
}

function buildHarnessAttempts(attempts, seenKeys, config, opts) {
  const {
    harnessName,
    tierOrModel,
    isTier,
    fallbackTier,
    requestedAccount,
    isPrimaryHarness,
    noFallback,
    strictAccount,
    strictModel,
    effortOverride = null,
  } = opts;

  const harnessEntry = config.harnesses[harnessName];
  if (!harnessEntry) die(`unknown harness: ${harnessName}`, 2);

  // Validate account and explicit model even if the CLI isn't installed so
  // typos fail fast rather than silently falling back.
  const primaryAccount = resolveDefaultAccount(harnessName, harnessEntry, requestedAccount);
  const primaryAcctObj = getAccountObject(harnessName, harnessEntry, primaryAccount);
  if (isPrimaryHarness && !isTier) {
    validateExplicitModelForAccount(harnessName, harnessEntry, primaryAcctObj, tierOrModel);
  }

  if (!findExecutable(harnessEntry.cli)) return false;

  appendAccountAttempts(attempts, seenKeys, {
    harnessName,
    cli: harnessEntry.cli,
    acctObj: primaryAcctObj,
    tierOrModel,
    isTier,
    fallbackTier,
    isPrimaryAccount: isPrimaryHarness,
    primaryReason: isPrimaryHarness ? 'primary' : 'harness-fallback',
    strictModel,
    noFallback,
    effortOverride,
  });

  if (harnessEntry.accounts && !noFallback && !strictAccount) {
    const fallbackOrder = Array.isArray(harnessEntry.fallback_accounts)
      ? harnessEntry.fallback_accounts
      : Object.keys(harnessEntry.accounts);
    for (const altAccount of fallbackOrder) {
      if (altAccount === primaryAccount) continue;
      if (!harnessEntry.accounts[altAccount]) continue;
      const altAcctObj = getAccountObject(harnessName, harnessEntry, altAccount);
      appendAccountAttempts(attempts, seenKeys, {
        harnessName,
        cli: harnessEntry.cli,
        acctObj: altAcctObj,
        tierOrModel: fallbackTier,
        isTier: true,
        fallbackTier,
        isPrimaryAccount: false,
        primaryReason: isPrimaryHarness ? 'account-fallback' : 'harness-fallback',
        strictModel,
        noFallback,
        effortOverride,
      });
    }
  }

  return true;
}

function formatAttempts(attempts, format) {
  if (format === 'json') {
    process.stdout.write(`${JSON.stringify(attempts, null, 2)}\n`);
    return;
  }
  for (const a of attempts) {
    const cols = [
      a.harness,
      a.account,
      a.cli,
      a.model,
      a.effort || '-',
      a.claude_config_dir || '-',
      a.reason,
    ];
    process.stdout.write(`${cols.join('\t')}\n`);
  }
}

function cmdPlanWorker(config, args) {
  let explicitAccount = null;
  let noFallback = false;
  let strictAccount = false;
  let strictModel = false;
  let format = 'tsv';
  const positional = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === '--account') {
      explicitAccount = args[++i];
      if (!explicitAccount) die('--account requires a value', 2);
    } else if (arg === '--no-fallback') {
      noFallback = true;
    } else if (arg === '--strict-account') {
      strictAccount = true;
    } else if (arg === '--strict-model') {
      strictModel = true;
    } else if (arg === '--format') {
      format = args[++i];
      if (format !== 'tsv' && format !== 'json') die('--format must be tsv or json', 2);
    } else if (arg.startsWith('-')) {
      die(`unknown option for plan-worker: ${arg}`, 2);
    } else {
      positional.push(arg);
    }
  }

  if (positional.length !== 2) {
    die('usage: model-registry.mjs plan-worker <harness[@account]> <tier-or-model> [--account <acct>] [--no-fallback] [--strict-account] [--strict-model] [--format tsv|json]', 2);
  }

  const { harness, inlineAccount } = parseHarnessSpec(positional[0]);
  const tierOrModel = positional[1];
  if (!config.harnesses[harness]) {
    die(`unknown harness '${harness}' (expected one of: ${KNOWN_HARNESSES.join(', ')})`, 2);
  }
  const account = explicitAccount || inlineAccount || null;
  const isTier = TIERS.includes(tierOrModel);

  const primaryEntry = config.harnesses[harness];
  const primaryAccount = resolveDefaultAccount(harness, primaryEntry, account);
  const primaryAcctObj = getAccountObject(harness, primaryEntry, primaryAccount);
  const fallbackTier = isTier ? tierOrModel : inferTierFromModel(primaryAcctObj, tierOrModel);

  const attempts = [];
  const seenKeys = new Set();

  const primaryInstalled = buildHarnessAttempts(attempts, seenKeys, config, {
    harnessName: harness,
    tierOrModel,
    isTier,
    fallbackTier,
    requestedAccount: account,
    isPrimaryHarness: true,
    noFallback,
    strictAccount,
    strictModel,
  });

  if (!primaryInstalled) {
    if (noFallback) {
      die(`requested harness CLI '${primaryEntry.cli}' is not installed on PATH (and --no-fallback is set)`);
    }
    process.stderr.write(`warning: CLI '${primaryEntry.cli}' for harness '${harness}' not found on PATH; planning cross-harness fallback\n`);
  }

  if (!noFallback) {
    for (const altHarness of config.fallback_order) {
      if (altHarness === harness) continue;
      if (!config.harnesses[altHarness]) continue;
      buildHarnessAttempts(attempts, seenKeys, config, {
        harnessName: altHarness,
        tierOrModel: fallbackTier,
        isTier: true,
        fallbackTier,
        requestedAccount: null,
        isPrimaryHarness: false,
        noFallback,
        strictAccount: false,
        strictModel,
      });
    }
  }

  if (attempts.length === 0) {
    die('no installed harness CLIs available on PATH');
  }

  formatAttempts(attempts, format);
}

function cmdPlanPeer(config, args) {
  let explicitAccount = null;
  let effortOverride = null;
  let noFallback = false;
  let strictAccount = false;
  let strictModel = false;
  let format = 'tsv';
  const positional = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === '--account') {
      explicitAccount = args[++i];
      if (!explicitAccount) die('--account requires a value', 2);
    } else if (arg === '--effort') {
      if (i + 1 >= args.length) {
        die(`--effort requires a value (expected one of: ${EFFORT_ORDER.join(', ')})`, 2);
      }
      effortOverride = args[++i];
      if (!VALID_EFFORTS.has(effortOverride)) {
        die(`invalid --effort '${effortOverride}' (expected one of: ${EFFORT_ORDER.join(', ')})`, 2);
      }
    } else if (arg === '--no-fallback') {
      noFallback = true;
    } else if (arg === '--strict-account') {
      strictAccount = true;
    } else if (arg === '--strict-model') {
      strictModel = true;
    } else if (arg === '--format') {
      format = args[++i];
      if (format !== 'tsv' && format !== 'json') die('--format must be tsv or json', 2);
    } else if (arg.startsWith('-')) {
      die(`unknown option for plan-peer: ${arg}`, 2);
    } else {
      positional.push(arg);
    }
  }

  if (positional.length !== 1) {
    die('usage: model-registry.mjs plan-peer <harness[@account]> [--account <acct>] [--effort <level>] [--no-fallback] [--strict-account] [--strict-model] [--format tsv|json]', 2);
  }

  const { harness, inlineAccount } = parseHarnessSpec(positional[0]);
  if (!config.harnesses[harness]) {
    die(`unknown harness '${harness}' (expected one of: ${KNOWN_HARNESSES.join(', ')})`, 2);
  }

  const attempts = [];
  const seenKeys = new Set();
  const installed = buildHarnessAttempts(attempts, seenKeys, config, {
    harnessName: harness,
    tierOrModel: 'review',
    isTier: true,
    fallbackTier: 'review',
    requestedAccount: explicitAccount || inlineAccount || null,
    isPrimaryHarness: true,
    noFallback,
    strictAccount,
    strictModel,
    effortOverride,
  });

  if (!installed) {
    // Distinct from exit 2 (validation/usage error) so peer-review.sh never
    // mistakes a bad --claude-account for an uninstalled CLI.
    process.exit(3);
  }

  formatAttempts(attempts, format);
}

function cmdPeers(config, args) {
  if (args.length !== 1) {
    die('usage: model-registry.mjs peers <exclude-harness>', 2);
  }
  const exclude = args[0];
  if (!config.harnesses[exclude]) {
    die(`unknown harness '${exclude}' (expected one of: ${KNOWN_HARNESSES.join(', ')})`, 2);
  }
  for (const h of KNOWN_HARNESSES) {
    if (h !== exclude) {
      process.stdout.write(`${h}\n`);
    }
  }
}

function cmdRoute(config, args) {
  let selfHarness = null;
  let format = 'tsv';
  const positional = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === '--self') {
      selfHarness = args[++i];
      if (!KNOWN_HARNESSES.includes(selfHarness)) {
        die(`invalid --self '${selfHarness}' (expected one of: ${KNOWN_HARNESSES.join(', ')})`, 2);
      }
    } else if (arg === '--format') {
      format = args[++i];
      if (format !== 'tsv' && format !== 'json') die('--format must be tsv or json', 2);
    } else if (arg.startsWith('-')) {
      die(`unknown option for route: ${arg}`, 2);
    } else {
      positional.push(arg);
    }
  }

  if (positional.length !== 1) {
    die(`usage: model-registry.mjs route <profile> [--self <agy|claude|codex>] [--format tsv|json]\nprofiles: ${Object.keys(config.routing).join(', ')}`, 2);
  }

  const profile = positional[0];
  const rule = config.routing[profile];
  if (!rule) {
    die(`unknown routing profile '${profile}' (available: ${Object.keys(config.routing).join(', ')})`, 2);
  }

  const effectiveHarness = rule.harness === 'self' ? (selfHarness || 'self') : rule.harness;
  let model = '';
  let effort = '';
  let nativeModel = '';
  let account = '';

  if (effectiveHarness !== 'self') {
    const hEntry = config.harnesses[effectiveHarness];
    const acctName = resolveDefaultAccount(effectiveHarness, hEntry, null);
    const acctObj = getAccountObject(effectiveHarness, hEntry, acctName);
    account = acctObj.account;
    model = acctObj.models[rule.tier];
    effort = acctObj.effort[rule.tier] || '';
    nativeModel = (hEntry.native_subagent_models && hEntry.native_subagent_models[rule.tier]) || model;
  }

  if (format === 'json') {
    process.stdout.write(`${JSON.stringify({
      profile,
      harness: effectiveHarness,
      account,
      tier: rule.tier,
      model,
      effort,
      native_model: nativeModel,
    }, null, 2)}\n`);
  } else {
    process.stdout.write(`${[effectiveHarness, account || '-', rule.tier, model || '-', effort || '-', nativeModel || '-'].join('\t')}\n`);
  }
}

function checkClaudeAuth(cliPath, envOverrides) {
  const env = { ...process.env };
  delete env.CLAUDE_CONFIG_DIR;
  if (process.env.SUPERPOWERS_ALLOW_CLAUDE_ENV_AUTH !== '1') {
    delete env.ANTHROPIC_API_KEY;
    delete env.ANTHROPIC_AUTH_TOKEN;
    delete env.CLAUDE_CODE_OAUTH_TOKEN;
  }
  Object.assign(env, envOverrides);
  const res = spawnSync(cliPath, ['auth', 'status'], {
    env,
    encoding: 'utf8',
    timeout: 5000,
  });
  const combined = `${res.stdout || ''}\n${res.stderr || ''}`;
  const match = combined.match(/\{[\s\S]*\}/);
  if (match) {
    try {
      const parsed = JSON.parse(match[0]);
      if (parsed.loggedIn) {
        return `logged in (${parsed.authMethod || 'unknown'}${parsed.subscriptionType ? `, ${parsed.subscriptionType}` : ''})`;
      }
      return 'not logged in';
    } catch {
      // fall through
    }
  }
  return res.status === 0 ? 'logged in' : 'auth status unavailable';
}

function checkCodexAuth(cliPath) {
  const res = spawnSync(cliPath, ['login', 'status'], {
    encoding: 'utf8',
    timeout: 5000,
  });
  const text = `${res.stdout || ''}${res.stderr || ''}`.trim().split('\n')[0] || '';
  if (res.status === 0 && text) return text;
  return text || 'not logged in';
}

function cmdCheck(config, configPath, args) {
  let skipAuth = false;
  for (const arg of args) {
    if (arg === '--skip-auth') {
      skipAuth = true;
    } else {
      die(`unknown option for --check: ${arg}`, 2);
    }
  }

  process.stdout.write(`Superpowers Model Registry: ${configPath} (schema v${config.version} OK)\n`);
  process.stdout.write(`Cross-harness fallback order: ${config.fallback_order.join(' -> ')}\n\n`);
  process.stdout.write('Harnesses:\n');

  let installedCount = 0;
  for (const h of KNOWN_HARNESSES) {
    const entry = config.harnesses[h];
    const binPath = findExecutable(entry.cli);
    if (binPath) installedCount += 1;
    const status = binPath ? `installed (${binPath})` : 'MISSING';

    if (entry.accounts) {
      const defaultAcct = resolveDefaultAccount(h, entry, null);
      process.stdout.write(`  ${h}: ${status} [default account: ${defaultAcct}]\n`);
      for (const acctName of Object.keys(entry.accounts)) {
        const acctObj = getAccountObject(h, entry, acctName);
        let authInfo = '';
        if (binPath && !skipAuth && h === 'claude') {
          authInfo = ` | auth: ${checkClaudeAuth(binPath, acctObj.env)}`;
        }
        const cfgNote = acctObj.env.CLAUDE_CONFIG_DIR ? ` (${acctObj.env.CLAUDE_CONFIG_DIR})` : ' (~/.claude)';
        const tierSummary = TIERS.map((t) => `${t}=${acctObj.models[t]}${acctObj.effort[t] ? `:${acctObj.effort[t]}` : ''}`).join(', ');
        process.stdout.write(`    - ${acctName}${cfgNote}${authInfo}\n`);
        process.stdout.write(`      tiers: ${tierSummary}\n`);
      }
    } else {
      let authInfo = '';
      if (binPath && !skipAuth) {
        if (h === 'codex') {
          authInfo = ` | auth: ${checkCodexAuth(binPath)}`;
        } else if (h === 'agy') {
          authInfo = ' | auth: unchecked (no non-interactive status probe)';
        }
      }
      const acctObj = getAccountObject(h, entry, null);
      const tierSummary = TIERS.map((t) => `${t}=${acctObj.models[t]}${acctObj.effort[t] ? `:${acctObj.effort[t]}` : ''}`).join(', ');
      process.stdout.write(`  ${h}: ${status}${authInfo}\n`);
      process.stdout.write(`    tiers: ${tierSummary}\n`);
    }
  }

  process.stdout.write('\nDefault Routing:\n');
  for (const [profile, rule] of Object.entries(config.routing)) {
    process.stdout.write(`  ${profile}: harness=${rule.harness}, tier=${rule.tier}\n`);
  }

  if (installedCount === 0) {
    die('no supported harness CLIs (agy, claude, codex) found on PATH');
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.length === 0 || args[0] === '-h' || args[0] === '--help') {
    process.stdout.write(
      'Usage:\n' +
      '  model-registry.mjs --check [--skip-auth]\n' +
      '  model-registry.mjs peers <exclude-harness>\n' +
      '  model-registry.mjs route <profile> [--self <agy|claude|codex>] [--format tsv|json]\n' +
      '  model-registry.mjs plan-worker <harness[@account]> <tier-or-model> [--account <acct>] [--no-fallback] [--strict-account] [--strict-model] [--format tsv|json]\n' +
      '  model-registry.mjs plan-peer <harness[@account]> [--account <acct>] [--effort <level>] [--no-fallback] [--strict-account] [--strict-model] [--format tsv|json]\n'
    );
    process.exit(0);
  }

  const configPath = getConfigPath();
  const config = loadAndValidateConfig(configPath);
  const cmd = args[0];
  const rest = args.slice(1);

  switch (cmd) {
    case '--check':
    case 'check':
      cmdCheck(config, configPath, rest);
      break;
    case 'plan-worker':
      cmdPlanWorker(config, rest);
      break;
    case 'plan-peer':
      cmdPlanPeer(config, rest);
      break;
    case 'peers':
      cmdPeers(config, rest);
      break;
    case 'route':
      cmdRoute(config, rest);
      break;
    default:
      die(`unknown subcommand: ${cmd}`, 2);
  }
}

main();
