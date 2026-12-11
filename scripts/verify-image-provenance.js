#!/usr/bin/env node
/**
 * ==============================================================================
 * GMS Container Image & Release Manifest Fail-Closed Provenance Verifier
 * ==============================================================================
 * Shared helper for CI (ci.yml) and Release Pipeline (release.yml) to verify:
 * 1. Exact 40-character hexadecimal Git SHA identity across source, CI, build,
 *    release, manifest, and container image labels.
 * 2. Mandatory OCI & GMS labels on all 3 production images:
 *      - org.opencontainers.image.revision
 *      - org.opencontainers.image.source
 *      - com.gms.git-sha
 *    Plus conflict detection if vcs-ref or any other revision label disagrees.
 * 3. Pre-publish local image validation (before docker push).
 * 4. Post-publish exact immutable registry digest validation (repo@sha256:...),
 *    verifying remote pull / registry manifest digest, strict non-empty
 *    RepoDigests, and labels.
 * 5. Fresh release manifest validation (rejecting stale repo manifests).
 * 6. Promotion governance: pre-promotion state snapshot, monotonic non-stale
 *    SHA enforcement (preventing older releases from overwriting newer stable
 *    pointers), and registry-direct verification of :latest and :stable tags.
 * ==============================================================================
 */

'use strict';

const fs = require('fs');
const https = require('https');
const { execFileSync } = require('child_process');

const FULL_SHA_RE = /^[a-f0-9]{40}$/i;
const DIGEST_RE = /^sha256:[a-f0-9]{64}$/i;
const VALID_REPO_DIGEST_RE = /^[^@\s]+@sha256:[a-f0-9]{64}$/i;
const DEFAULT_EXPECTED_SOURCE = 'https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System';

function assertFullSha40(value, fieldName) {
  const normalized = String(value || '').trim().toLowerCase();
  if (!FULL_SHA_RE.test(normalized)) {
    throw new Error(
      `CRITICAL PROVENANCE FAILURE: [${fieldName}] must be a full 40-character hexadecimal Git SHA (got "${value || ''}"). Short or malformed SHAs are rejected.`
    );
  }
  return normalized;
}

function assertSha256Digest(value, fieldName) {
  const normalized = String(value || '').trim().toLowerCase();
  if (!DIGEST_RE.test(normalized)) {
    throw new Error(
      `CRITICAL PROVENANCE FAILURE: [${fieldName}] must be a valid sha256:<64 hex> digest (got "${value || ''}").`
    );
  }
  return normalized;
}

function validateImageLabels(labelsObj, expectedSha, expectedSource, imageRef) {
  const normalizedExpectedSha = assertFullSha40(expectedSha, 'expectedSha');
  const normalizedExpectedSource = String(expectedSource || DEFAULT_EXPECTED_SOURCE).trim().replace(/\.git$/i, '');

  if (!labelsObj || typeof labelsObj !== 'object' || Object.keys(labelsObj).length === 0) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Image [${imageRef}] has empty or missing container labels.`);
  }

  const rev = String(labelsObj['org.opencontainers.image.revision'] || '').trim();
  const gmsSha = String(labelsObj['com.gms.git-sha'] || '').trim();
  const source = String(labelsObj['org.opencontainers.image.source'] || '').trim().replace(/\.git$/i, '');
  const vcsRef = String(labelsObj['vcs-ref'] || '').trim();

  if (!rev) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Image [${imageRef}] missing required label [org.opencontainers.image.revision].`);
  }
  if (!gmsSha) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Image [${imageRef}] missing required label [com.gms.git-sha].`);
  }
  if (!source) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Image [${imageRef}] missing required label [org.opencontainers.image.source].`);
  }

  const normRev = assertFullSha40(rev, `${imageRef} label org.opencontainers.image.revision`);
  const normGms = assertFullSha40(gmsSha, `${imageRef} label com.gms.git-sha`);

  if (normRev !== normGms) {
    throw new Error(
      `CRITICAL PROVENANCE CONFLICT: Image [${imageRef}] has conflicting revision labels: org.opencontainers.image.revision=${normRev} vs com.gms.git-sha=${normGms}.`
    );
  }

  if (vcsRef) {
    const normVcs = assertFullSha40(vcsRef, `${imageRef} label vcs-ref`);
    if (normVcs !== normRev) {
      throw new Error(
        `CRITICAL PROVENANCE CONFLICT: Image [${imageRef}] has conflicting vcs-ref=${normVcs} vs org.opencontainers.image.revision=${normRev}.`
      );
    }
  }

  if (normRev !== normalizedExpectedSha) {
    throw new Error(
      `CRITICAL PROVENANCE MISMATCH: Image [${imageRef}] revision [${normRev}] does not match expected 40-char SHA [${normalizedExpectedSha}].`
    );
  }

  if (source.toLowerCase() !== normalizedExpectedSource.toLowerCase()) {
    throw new Error(
      `CRITICAL PROVENANCE MISMATCH: Image [${imageRef}] org.opencontainers.image.source [${source}] does not match expected repository [${normalizedExpectedSource}].`
    );
  }

  return {
    revision: normRev,
    gmsGitSha: normGms,
    source
  };
}

function validateManifestProvenance(manifest, options = {}) {
  const {
    expectedSha,
    expectedCiSha,
    expectedBuildSha,
    expectedReleaseSha,
    expectedSource = DEFAULT_EXPECTED_SOURCE,
    expectedDigests = {},
    expectedImages = {},
    maxAgeHours = 24
  } = options;

  if (!manifest || typeof manifest !== 'object') {
    throw new Error('CRITICAL PROVENANCE FAILURE: Release manifest is null or not an object.');
  }
  if (manifest.manifestType !== 'PRODUCTION_RELEASE') {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Stale or non-production manifestType [${manifest.manifestType || 'MISSING'}]; expected PRODUCTION_RELEASE.`);
  }

  const normSha = assertFullSha40(expectedSha, 'expectedSha');
  const shaFields = ['release', 'gitSha', 'sourceSha', 'ciPassedSha', 'buildSha', 'releaseSha', 'manifestSha'];
  for (const field of shaFields) {
    const actual = assertFullSha40(manifest[field], `manifest.${field}`);
    if (actual !== normSha) {
      throw new Error(`CRITICAL PROVENANCE MISMATCH: manifest.${field} [${actual}] !== expected [${normSha}].`);
    }
  }

  if (expectedCiSha && assertFullSha40(expectedCiSha, 'expectedCiSha') !== normSha) {
    throw new Error('CRITICAL PROVENANCE MISMATCH: ciPassedSha !== expectedSha.');
  }
  if (expectedBuildSha && assertFullSha40(expectedBuildSha, 'expectedBuildSha') !== normSha) {
    throw new Error('CRITICAL PROVENANCE MISMATCH: buildSha !== expectedSha.');
  }
  if (expectedReleaseSha && assertFullSha40(expectedReleaseSha, 'expectedReleaseSha') !== normSha) {
    throw new Error('CRITICAL PROVENANCE MISMATCH: releaseSha !== expectedSha.');
  }

  if (!manifest.timestamp || Number.isNaN(Date.parse(manifest.timestamp))) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Manifest missing valid ISO-8601 timestamp (got "${manifest.timestamp || ''}").`);
  }
  const ageHours = (Date.now() - Date.parse(manifest.timestamp)) / 3600000;
  if (maxAgeHours > 0 && ageHours > maxAgeHours) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Stale release manifest detected! Timestamp [${manifest.timestamp}] is ${ageHours.toFixed(2)}h old (max ${maxAgeHours}h).`);
  }

  const prov = manifest.provenance || {};
  if (!prov.sourceShaEqualsTestedSha || !prov.testedShaEqualsBuiltSha || !prov.builtShaEqualsReleaseSha || !prov.allShasFull40Char) {
    throw new Error(`CRITICAL PROVENANCE FAILURE: Manifest provenance flags incomplete or false: ${JSON.stringify(prov)}`);
  }

  for (const role of ['backend', 'migrator', 'frontend']) {
    const entry = manifest[role];
    if (!entry || typeof entry !== 'object') {
      throw new Error(`CRITICAL PROVENANCE FAILURE: Manifest missing [${role}] section.`);
    }
    const actualDigest = assertSha256Digest(entry.digest, `manifest.${role}.digest`);
    if (expectedDigests[role]) {
      const expDig = assertSha256Digest(expectedDigests[role], `expectedDigests.${role}`);
      if (actualDigest !== expDig) {
        throw new Error(`CRITICAL PROVENANCE MISMATCH: manifest.${role}.digest [${actualDigest}] !== expected [${expDig}].`);
      }
    }
    if (expectedImages[role] && entry.image !== expectedImages[role]) {
      throw new Error(`CRITICAL PROVENANCE MISMATCH: manifest.${role}.image [${entry.image}] !== expected [${expectedImages[role]}].`);
    }
    if (!entry.labels || typeof entry.labels !== 'object') {
      throw new Error(`CRITICAL PROVENANCE FAILURE: manifest.${role} missing verified image labels record.`);
    }
    validateImageLabels(entry.labels, normSha, expectedSource, `manifest.${role}.labels`);
  }

  return true;
}

function defaultDockerInspect(target) {
  const out = execFileSync('docker', ['inspect', '--format', '{{json .}}', target], { encoding: 'utf8' });
  const parsed = JSON.parse(out);
  return Array.isArray(parsed) ? parsed[0] : parsed;
}

function defaultDockerPull(target) {
  execFileSync('docker', ['pull', target], { stdio: 'inherit' });
}

function verifyLocalImages({ refs, expectedSha, expectedSource, inspector = defaultDockerInspect }) {
  const verified = {};
  for (const [role, ref] of Object.entries(refs)) {
    const inspected = inspector(ref);
    const labels = (inspected && inspected.Config && inspected.Config.Labels) || {};
    const info = validateImageLabels(labels, expectedSha, expectedSource, ref);
    verified[role] = { ref, labels: info };
  }
  return verified;
}

/**
 * P0-02 Fail-Closed RepoDigests Verification:
 * Rejects null, missing, non-array, empty [], malformed entries,
 * or RepoDigests not matching the exact expected repository@sha256:digest.
 */
function assertStrictRepoDigests(inspected, immutableRef) {
  if (!inspected || !Array.isArray(inspected.RepoDigests) || inspected.RepoDigests.length === 0) {
    throw new Error(
      `CRITICAL REGISTRY DIGEST FAILURE: [${immutableRef}] has missing or empty RepoDigests (fail-closed).`
    );
  }

  const repoDigests = inspected.RepoDigests;
  for (const entry of repoDigests) {
    if (typeof entry !== 'string' || !VALID_REPO_DIGEST_RE.test(entry.trim())) {
      throw new Error(
        `CRITICAL REGISTRY DIGEST FAILURE: [${immutableRef}] contains malformed RepoDigests entry: ${JSON.stringify(entry)}.`
      );
    }
  }

  const digestMatch = repoDigests.some((rd) => rd.trim().toLowerCase() === immutableRef.toLowerCase());
  if (!digestMatch) {
    throw new Error(
      `CRITICAL REGISTRY DIGEST MISMATCH: [${immutableRef}] RepoDigests ${JSON.stringify(repoDigests)} does not match expected immutable digest.`
    );
  }

  return repoDigests;
}

function verifyPublishedDigestImages({
  refs,
  expectedSha,
  expectedSource,
  pullFirst = true,
  puller = defaultDockerPull,
  inspector = defaultDockerInspect
}) {
  const normSha = assertFullSha40(expectedSha, 'expectedSha');
  const verified = {};

  for (const [role, entry] of Object.entries(refs)) {
    const repo = entry.image;
    const digest = assertSha256Digest(entry.digest, `${role}.digest`);
    const immutableRef = `${repo}@${digest}`;

    if (pullFirst) {
      puller(immutableRef);
    }

    const inspected = inspector(immutableRef);
    const labels = (inspected && inspected.Config && inspected.Config.Labels) || {};
    const labelInfo = validateImageLabels(labels, normSha, expectedSource, immutableRef);
    const repoDigests = assertStrictRepoDigests(inspected, immutableRef);

    verified[role] = {
      image: repo,
      digest,
      immutableRef,
      repoDigests,
      labels: labelInfo
    };
  }
  return verified;
}

function httpGetJsonOrRaw(url, headers = {}, redirectDepth = 0) {
  if (redirectDepth > 5) {
    return Promise.reject(new Error(`Too many redirects fetching ${url}`));
  }
  return new Promise((resolve, reject) => {
    const u = new URL(url);
    const req = https.request(
      {
        hostname: u.hostname,
        port: u.port || 443,
        path: u.pathname + u.search,
        method: 'GET',
        headers
      },
      (res) => {
        if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
          res.resume();
          const nextUrl = new URL(res.headers.location, url).toString();
          // Strip Authorization when redirected off registry host (e.g., to CDN blob storage)
          const nextHost = new URL(nextUrl).hostname;
          const nextHeaders = nextHost === u.hostname ? headers : {};
          return resolve(httpGetJsonOrRaw(nextUrl, nextHeaders, redirectDepth + 1));
        }
        let body = '';
        res.on('data', (chunk) => {
          body += chunk;
        });
        res.on('end', () => {
          resolve({ status: res.statusCode, headers: res.headers, body });
        });
      }
    );
    req.on('error', reject);
    req.setTimeout(15000, () => {
      req.destroy(new Error(`Timeout fetching ${url}`));
    });
    req.end();
  });
}

function splitImageReference(fullRepo) {
  const clean = String(fullRepo || '').trim();
  const firstSlash = clean.indexOf('/');
  if (firstSlash === -1) {
    return { registryHost: 'ghcr.io', repository: clean };
  }
  return {
    registryHost: clean.slice(0, firstSlash),
    repository: clean.slice(firstSlash + 1)
  };
}

/**
 * P1-01 Direct Registry Tag Inspection (bypasses local Docker cache):
 * Fetches manifest digest + config blob labels directly from OCI Registry v2.
 */
async function inspectRegistryTagDirect({
  imageRepo,
  tag,
  token = process.env.GH_TOKEN || process.env.GITHUB_TOKEN || '',
  actor = process.env.GITHUB_ACTOR || '',
  requestFn = httpGetJsonOrRaw
}) {
  const { registryHost, repository } = splitImageReference(imageRepo);
  const tokenHeaders = {};
  if (token) {
    const user = actor || 'x-access-token';
    tokenHeaders.Authorization = 'Basic ' + Buffer.from(`${user}:${token}`).toString('base64');
  }

  const tokRes = await requestFn(
    `https://${registryHost}/token?service=${encodeURIComponent(registryHost)}&scope=${encodeURIComponent(`repository:${repository}:pull`)}`,
    tokenHeaders
  );
  if (tokRes.status !== 200) {
    throw new Error(`Registry token exchange failed for ${imageRepo}:${tag} (HTTP ${tokRes.status}): ${tokRes.body}`);
  }
  const bearer = JSON.parse(tokRes.body || '{}').token;
  if (!bearer) {
    throw new Error(`Registry token response missing bearer token for ${imageRepo}:${tag}`);
  }

  const acceptHeader = [
    'application/vnd.oci.image.index.v1+json',
    'application/vnd.oci.image.manifest.v1+json',
    'application/vnd.docker.distribution.manifest.v2+json',
    'application/vnd.docker.distribution.manifest.list.v2+json'
  ].join(', ');

  const manRes = await requestFn(`https://${registryHost}/v2/${repository}/manifests/${encodeURIComponent(tag)}`, {
    Authorization: `Bearer ${bearer}`,
    Accept: acceptHeader
  });

  if (manRes.status === 404) {
    return { exists: false, status: 404, imageRepo, tag, digest: null, labels: {} };
  }
  if (manRes.status !== 200) {
    throw new Error(`Registry manifest fetch failed for ${imageRepo}:${tag} (HTTP ${manRes.status}): ${manRes.body}`);
  }

  const rawContentDigest = String(manRes.headers['docker-content-digest'] || '').trim().toLowerCase();
  const digest = assertSha256Digest(rawContentDigest, `${imageRepo}:${tag} docker-content-digest`);
  const manifestObj = JSON.parse(manRes.body || '{}');

  let cfgDigest = manifestObj && manifestObj.config ? manifestObj.config.digest : null;
  if (!cfgDigest && Array.isArray(manifestObj.manifests) && manifestObj.manifests.length > 0) {
    const preferred =
      manifestObj.manifests.find(
        (m) => m.platform && m.platform.os === 'linux' && m.platform.architecture === 'amd64'
      ) ||
      manifestObj.manifests.find((m) => m.platform && m.platform.architecture && m.platform.architecture !== 'unknown') ||
      manifestObj.manifests[0];

    const subManRes = await requestFn(`https://${registryHost}/v2/${repository}/manifests/${preferred.digest}`, {
      Authorization: `Bearer ${bearer}`,
      Accept: 'application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
    });
    if (subManRes.status !== 200) {
      throw new Error(`Registry submanifest fetch failed for ${imageRepo}@${preferred.digest} (HTTP ${subManRes.status})`);
    }
    const subManifestObj = JSON.parse(subManRes.body || '{}');
    cfgDigest = subManifestObj && subManifestObj.config ? subManifestObj.config.digest : null;
  }

  if (!cfgDigest) {
    throw new Error(`Registry manifest for ${imageRepo}:${tag} does not reference a config blob.`);
  }

  const cfgRes = await requestFn(`https://${registryHost}/v2/${repository}/blobs/${cfgDigest}`, {
    Authorization: `Bearer ${bearer}`
  });
  if (cfgRes.status !== 200) {
    throw new Error(`Registry config blob fetch failed for ${imageRepo}:${tag} (${cfgDigest}, HTTP ${cfgRes.status})`);
  }
  const cfgObj = JSON.parse(cfgRes.body || '{}');
  const labels = (cfgObj && cfgObj.config && cfgObj.config.Labels) || {};

  return {
    exists: true,
    status: 200,
    imageRepo,
    tag,
    digest,
    labels
  };
}

function defaultGitIsAncestor(ancestorSha, descendantSha) {
  try {
    execFileSync('git', ['merge-base', '--is-ancestor', ancestorSha, descendantSha], { stdio: 'ignore' });
    return true;
  } catch (err) {
    if (err && err.status === 1) {
      return false;
    }
    throw new Error(`Git ancestry check failed between ${ancestorSha} and ${descendantSha}: ${err.message}`);
  }
}

/**
 * P1-01 Monotonic Promotion Guard:
 * Prevents an older release from overwriting :latest / :stable of a newer release.
 */
function assertPromotionNotStale({
  targetSha,
  currentMasterSha = '',
  currentRegistryRevision = '',
  isAncestorFn = defaultGitIsAncestor
}) {
  const normTarget = assertFullSha40(targetSha, 'targetSha');

  if (currentMasterSha) {
    const normMaster = assertFullSha40(currentMasterSha, 'currentMasterSha');
    if (normTarget !== normMaster) {
      throw new Error(
        `CRITICAL PROMOTION GOVERNANCE BLOCK: Target release [${normTarget}] is not current master HEAD [${normMaster}]. Older releases cannot overwrite newer stable pointers.`
      );
    }
  }

  if (currentRegistryRevision) {
    const normExisting = assertFullSha40(currentRegistryRevision, 'currentRegistryRevision');
    if (normExisting !== normTarget) {
      if (isAncestorFn(normTarget, normExisting)) {
        throw new Error(
          `CRITICAL PROMOTION GOVERNANCE BLOCK: Target release [${normTarget}] is strictly older than currently promoted stable revision [${normExisting}]. Refusing to overwrite newer stable pointer.`
        );
      }
      if (!isAncestorFn(normExisting, normTarget)) {
        throw new Error(
          `CRITICAL PROMOTION GOVERNANCE BLOCK: Currently promoted stable revision [${normExisting}] is not an ancestor of target release [${normTarget}]. Refusing divergent/non-fast-forward promotion.`
        );
      }
    }
  }

  return true;
}

async function verifyPromotedTagsAgainstRegistry({
  repos,
  tagNames = ['latest', 'stable'],
  expectedSha,
  expectedSource,
  expectedDigestsByRepo,
  inspector = inspectRegistryTagDirect
}) {
  const normSha = assertFullSha40(expectedSha, 'expectedSha');
  const results = {};

  for (const repo of repos) {
    const expectedDigest = assertSha256Digest(expectedDigestsByRepo[repo], `expectedDigestsByRepo[${repo}]`);
    results[repo] = {};
    for (const tag of tagNames) {
      const regInfo = await inspector({ imageRepo: repo, tag });
      if (!regInfo || !regInfo.exists) {
        throw new Error(`CRITICAL PROMOTION VERIFICATION FAILURE: Registry tag [${repo}:${tag}] does not exist after promotion.`);
      }
      const actualDigest = assertSha256Digest(regInfo.digest, `${repo}:${tag} registry digest`);
      if (actualDigest !== expectedDigest) {
        throw new Error(
          `CRITICAL PROMOTION DIGEST MISMATCH: Remote registry [${repo}:${tag}] resolves to [${actualDigest}], expected [${expectedDigest}].`
        );
      }
      validateImageLabels(regInfo.labels, normSha, expectedSource, `${repo}:${tag} (registry)`);
      results[repo][tag] = {
        digest: actualDigest,
        labels: {
          revision: regInfo.labels['org.opencontainers.image.revision'],
          gmsGitSha: regInfo.labels['com.gms.git-sha'],
          source: regInfo.labels['org.opencontainers.image.source']
        }
      };
    }
  }
  return results;
}

/**
 * Post-Compensation Rollback Registry Verification:
 * Directly queries the remote OCI registry to confirm every previously existing
 * mutated pointer (:latest / :stable) was cleanly reverted back to its exact
 * pre-promotion immutable digest. Fails closed if any pointer did not revert.
 */
async function verifyRollbackRegistryTags({
  targets,
  snapshot,
  inspector = inspectRegistryTagDirect
}) {
  const report = [];
  const failures = [];

  for (const entry of targets) {
    const { imageRepo, tag } = entry;
    const prev = snapshot && snapshot[imageRepo] && snapshot[imageRepo][tag];
    if (!prev || !prev.exists || !prev.digest) {
      report.push({
        imageRepo,
        tag,
        status: 'NEW_TAG_NO_PRIOR_DIGEST',
        expectedRollbackDigest: null,
        actualRegistryDigest: null,
        reverted: null
      });
      continue;
    }

    const expectedRollbackDigest = assertSha256Digest(prev.digest, `${imageRepo}:${tag} prior digest`);
    const live = await inspector({ imageRepo, tag });
    if (!live || !live.exists || !live.digest) {
      failures.push(`${imageRepo}:${tag} missing in registry after rollback (expected ${expectedRollbackDigest})`);
      report.push({
        imageRepo,
        tag,
        status: 'ROLLBACK_MISSING_TAG',
        expectedRollbackDigest,
        actualRegistryDigest: null,
        reverted: false
      });
      continue;
    }

    const actualDigest = assertSha256Digest(live.digest, `${imageRepo}:${tag} post-rollback digest`);
    const reverted = actualDigest === expectedRollbackDigest;
    if (!reverted) {
      failures.push(`${imageRepo}:${tag} registry digest [${actualDigest}] !== prior rollback digest [${expectedRollbackDigest}]`);
    }
    report.push({
      imageRepo,
      tag,
      status: reverted ? 'REVERTED_VERIFIED' : 'ROLLBACK_DIGEST_MISMATCH',
      expectedRollbackDigest,
      actualRegistryDigest: actualDigest,
      reverted
    });
  }

  if (failures.length > 0) {
    throw new Error(
      `CRITICAL ROLLBACK VERIFICATION FAILURE: One or more registry pointers failed post-compensation verification: ${failures.join('; ')}`
    );
  }

  return report;
}

function parseArgs(argv) {
  const args = {};
  for (let i = 2; i < argv.length; i += 1) {
    const token = argv[i];
    if (token.startsWith('--')) {
      const eq = token.indexOf('=');
      if (eq !== -1) {
        args[token.slice(2, eq)] = token.slice(eq + 1);
      } else {
        const next = argv[i + 1];
        if (next && !next.startsWith('--')) {
          args[token.slice(2)] = next;
          i += 1;
        } else {
          args[token.slice(2)] = 'true';
        }
      }
    }
  }
  return args;
}

async function main() {
  const args = parseArgs(process.argv);
  const mode = args.mode || 'pre-publish';
  const expectedSha = args['git-sha'];
  const expectedSource = args.source || DEFAULT_EXPECTED_SOURCE;

  if (mode === 'pre-publish') {
    const refs = {
      backend: args.backend,
      migrator: args.migrator,
      frontend: args.frontend
    };
    const res = verifyLocalImages({ refs, expectedSha, expectedSource });
    console.log('[PRE-PUBLISH PROVENANCE PASS]', JSON.stringify(res, null, 2));
    return;
  }

  if (mode === 'post-publish') {
    const refs = {
      backend: { image: args['backend-repo'], digest: args['backend-digest'] },
      migrator: { image: args['migrator-repo'], digest: args['migrator-digest'] },
      frontend: { image: args['frontend-repo'], digest: args['frontend-digest'] }
    };
    const res = verifyPublishedDigestImages({
      refs,
      expectedSha,
      expectedSource,
      pullFirst: args['no-pull'] !== 'true'
    });
    if (args.manifest) {
      const manifestRaw = fs.readFileSync(args.manifest, 'utf8');
      const manifest = JSON.parse(manifestRaw);
      validateManifestProvenance(manifest, {
        expectedSha,
        expectedCiSha: args['ci-sha'],
        expectedBuildSha: args['build-sha'],
        expectedReleaseSha: args['release-sha'],
        expectedSource,
        expectedImages: {
          backend: args['backend-repo'],
          migrator: args['migrator-repo'],
          frontend: args['frontend-repo']
        },
        expectedDigests: {
          backend: args['backend-digest'],
          migrator: args['migrator-digest'],
          frontend: args['frontend-digest']
        },
        maxAgeHours: Number(args['max-age-hours'] || 24)
      });
    }
    console.log('[POST-PUBLISH REGISTRY PROVENANCE PASS]', JSON.stringify(res, null, 2));
    return;
  }

  if (mode === 'manifest-only') {
    const manifest = JSON.parse(fs.readFileSync(args.manifest, 'utf8'));
    validateManifestProvenance(manifest, {
      expectedSha,
      expectedCiSha: args['ci-sha'],
      expectedBuildSha: args['build-sha'],
      expectedReleaseSha: args['release-sha'],
      expectedSource,
      expectedImages: {
        backend: args['backend-repo'],
        migrator: args['migrator-repo'],
        frontend: args['frontend-repo']
      },
      expectedDigests: {
        backend: args['backend-digest'],
        migrator: args['migrator-digest'],
        frontend: args['frontend-digest']
      },
      maxAgeHours: Number(args['max-age-hours'] || 24)
    });
    console.log('[MANIFEST PROVENANCE PASS]', args.manifest);
    return;
  }

  if (mode === 'snapshot-promotion-state') {
    const repos = [args['backend-repo'], args['migrator-repo'], args['frontend-repo']].filter(Boolean);
    const snapshot = {};
    for (const repo of repos) {
      snapshot[repo] = {};
      for (const tag of ['latest', 'stable']) {
        const info = await inspectRegistryTagDirect({ imageRepo: repo, tag });
        snapshot[repo][tag] = info;
        const existingRev = info.exists && info.labels ? info.labels['org.opencontainers.image.revision'] : '';
        if (existingRev && FULL_SHA_RE.test(String(existingRev).trim())) {
          assertPromotionNotStale({
            targetSha: expectedSha,
            currentMasterSha: args['master-sha'] || '',
            currentRegistryRevision: existingRev
          });
        }
      }
    }
    if (args['master-sha']) {
      assertPromotionNotStale({
        targetSha: expectedSha,
        currentMasterSha: args['master-sha']
      });
    }
    if (args.out) {
      fs.writeFileSync(args.out, JSON.stringify({ capturedAt: new Date().toISOString(), snapshot }, null, 2), 'utf8');
    }
    console.log('[PRE-PROMOTION MONOTONICITY & SNAPSHOT PASS]');
    return;
  }

  if (mode === 'verify-registry-tags') {
    const repos = [args['backend-repo'], args['migrator-repo'], args['frontend-repo']];
    const expectedDigestsByRepo = {
      [args['backend-repo']]: args['backend-digest'],
      [args['migrator-repo']]: args['migrator-digest'],
      [args['frontend-repo']]: args['frontend-digest']
    };
    const res = await verifyPromotedTagsAgainstRegistry({
      repos,
      tagNames: ['latest', 'stable'],
      expectedSha,
      expectedSource,
      expectedDigestsByRepo
    });
    console.log('[REGISTRY-DIRECT PROMOTION VERIFICATION PASS]', JSON.stringify(res, null, 2));
    return;
  }

  if (mode === 'verify-rollback-tags') {
    const snapRaw = fs.readFileSync(args.snapshot, 'utf8');
    const snapObj = JSON.parse(snapRaw);
    const snapshot = snapObj.snapshot || snapObj;
    const rawTargets = (args.targets || '')
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean)
      .map((pair) => {
        const [imageRepo, tag] = pair.split('|');
        return { imageRepo, tag };
      });
    const report = await verifyRollbackRegistryTags({ targets: rawTargets, snapshot });
    if (args.out) {
      fs.writeFileSync(
        args.out,
        JSON.stringify(
          {
            status: 'ROLLED_BACK_VERIFIED',
            releaseSha: expectedSha || '',
            deploymentReferencePolicy: 'IMMUTABLE_DIGEST_ONLY',
            timestamp: new Date().toISOString(),
            rollbackVerifications: report
          },
          null,
          2
        ),
        'utf8'
      );
    }
    console.log('[REGISTRY ROLLBACK VERIFICATION PASS]', JSON.stringify(report, null, 2));
    return;
  }

  throw new Error(`Unknown mode: ${mode}`);
}

if (require.main === module) {
  main().catch((err) => {
    console.error(err && err.message ? err.message : err);
    process.exit(1);
  });
}

module.exports = {
  FULL_SHA_RE,
  DIGEST_RE,
  VALID_REPO_DIGEST_RE,
  DEFAULT_EXPECTED_SOURCE,
  assertFullSha40,
  assertSha256Digest,
  assertStrictRepoDigests,
  assertPromotionNotStale,
  validateImageLabels,
  validateManifestProvenance,
  verifyLocalImages,
  verifyPublishedDigestImages,
  inspectRegistryTagDirect,
  verifyPromotedTagsAgainstRegistry,
  verifyRollbackRegistryTags
};
