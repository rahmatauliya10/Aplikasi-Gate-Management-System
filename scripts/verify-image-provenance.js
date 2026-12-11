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
 *    verifying remote pull / registry manifest digest, RepoDigests, and labels.
 * 5. Fresh release manifest validation (rejecting stale repo manifests).
 * ==============================================================================
 */

'use strict';

const fs = require('fs');
const { execFileSync } = require('child_process');

const FULL_SHA_RE = /^[a-f0-9]{40}$/i;
const DIGEST_RE = /^sha256:[a-f0-9]{64}$/i;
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

    const repoDigests = Array.isArray(inspected && inspected.RepoDigests) ? inspected.RepoDigests : [];
    const digestMatch = repoDigests.some((rd) => rd.toLowerCase() === immutableRef.toLowerCase());
    if (repoDigests.length > 0 && !digestMatch) {
      throw new Error(
        `CRITICAL REGISTRY DIGEST MISMATCH: [${immutableRef}] RepoDigests ${JSON.stringify(repoDigests)} does not match expected immutable digest.`
      );
    }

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

function main() {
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

  throw new Error(`Unknown mode: ${mode}`);
}

if (require.main === module) {
  try {
    main();
  } catch (err) {
    console.error(err && err.message ? err.message : err);
    process.exit(1);
  }
}

module.exports = {
  FULL_SHA_RE,
  DIGEST_RE,
  DEFAULT_EXPECTED_SOURCE,
  assertFullSha40,
  assertSha256Digest,
  validateImageLabels,
  validateManifestProvenance,
  verifyLocalImages,
  verifyPublishedDigestImages
};
