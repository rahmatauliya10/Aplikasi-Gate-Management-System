#!/usr/bin/env node
/**
 * ==============================================================================
 * GMS Image Provenance Regression Test Suite (Node / CI Gate)
 * ==============================================================================
 * Tests all 8 P0 fail-closed provenance failure scenarios against
 * scripts/verify-image-provenance.js:
 *   1. Missing revision label (revision / com.gms.git-sha / source)
 *   2. Invalid revision label
 *   3. Mismatched revision SHA
 *   4. Short SHA rejection for new production target
 *   5. Conflicting revision labels
 *   6. Digest mismatch
 *   7. Stale release manifest
 *   8. Registry image provenance mismatch
 * ==============================================================================
 */

'use strict';

const assert = require('assert');
const {
  validateImageLabels,
  validateManifestProvenance,
  verifyLocalImages,
  verifyPublishedDigestImages,
  assertPromotionNotStale,
  verifyPromotedTagsAgainstRegistry,
  verifyRollbackRegistryTags
} = require('./verify-image-provenance');

const SHA_A = 'ce7be86273d1adb00994feee278d092edb9e1376';
const SHA_B = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc';
const SHORT_SHA = 'ce7be86';
const SOURCE = 'https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System';
const DIGEST_A = 'sha256:e2473b77c1fae5aa14c79148836322851038746aec56d6a9f272ea945f1dba2b';
const DIGEST_B = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c';

function expectThrows(fn, pattern, testName) {
  let thrown = null;
  try {
    fn();
  } catch (err) {
    thrown = err;
  }
  assert(thrown, `FAIL [${testName}]: expected error matching ${pattern}, but succeeded!`);
  assert(
    pattern.test(thrown.message),
    `FAIL [${testName}]: expected message matching ${pattern}, got: ${thrown.message}`
  );
  console.log(`  [PASS] ${testName}`);
}

console.log('==============================================================================');
console.log('Running P0 Container & Release Provenance Regression Tests (Node)...');
console.log('==============================================================================');

// 1. Missing revision label
expectThrows(
  () => validateImageLabels({}, SHA_A, SOURCE, 'gms-backend:test'),
  /empty or missing container labels/i,
  '1a. Reject empty labels'
);
expectThrows(
  () =>
    validateImageLabels(
      { 'com.gms.git-sha': SHA_A, 'org.opencontainers.image.source': SOURCE },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /missing required label \[org\.opencontainers\.image\.revision\]/i,
  '1b. Reject missing org.opencontainers.image.revision'
);
expectThrows(
  () =>
    validateImageLabels(
      { 'org.opencontainers.image.revision': SHA_A, 'org.opencontainers.image.source': SOURCE },
      SHA_A,
      SOURCE,
      'gms-migrator:test'
    ),
  /missing required label \[com\.gms\.git-sha\]/i,
  '1c. Reject missing com.gms.git-sha'
);
expectThrows(
  () =>
    validateImageLabels(
      { 'org.opencontainers.image.revision': SHA_A, 'com.gms.git-sha': SHA_A },
      SHA_A,
      SOURCE,
      'gms-frontend:test'
    ),
  /missing required label \[org\.opencontainers\.image\.source\]/i,
  '1d. Reject missing org.opencontainers.image.source'
);

// 2. Invalid revision label
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': 'not-a-valid-sha',
        'com.gms.git-sha': 'not-a-valid-sha',
        'org.opencontainers.image.source': SOURCE
      },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /full 40-character hexadecimal Git SHA/i,
  '2. Reject invalid non-hex revision label'
);

// 3. Mismatched revision SHA
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': SHA_B,
        'com.gms.git-sha': SHA_B,
        'org.opencontainers.image.source': SOURCE
      },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /CRITICAL PROVENANCE MISMATCH/i,
  '3. Reject mismatched revision SHA'
);

// 4. Short SHA rejection for new production target
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': SHORT_SHA,
        'com.gms.git-sha': SHORT_SHA,
        'org.opencontainers.image.source': SOURCE
      },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /full 40-character hexadecimal Git SHA/i,
  '4a. Reject short SHA in image label'
);
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': SHA_A,
        'com.gms.git-sha': SHA_A,
        'org.opencontainers.image.source': SOURCE
      },
      SHORT_SHA,
      SOURCE,
      'gms-backend:test'
    ),
  /full 40-character hexadecimal Git SHA/i,
  '4b. Reject short expected SHA for production target'
);

// 5. Conflicting revision labels
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': SHA_A,
        'com.gms.git-sha': SHA_B,
        'org.opencontainers.image.source': SOURCE
      },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /CRITICAL PROVENANCE CONFLICT/i,
  '5a. Reject conflicting org.opencontainers.image.revision vs com.gms.git-sha'
);
expectThrows(
  () =>
    validateImageLabels(
      {
        'org.opencontainers.image.revision': SHA_A,
        'com.gms.git-sha': SHA_A,
        'vcs-ref': SHA_B,
        'org.opencontainers.image.source': SOURCE
      },
      SHA_A,
      SOURCE,
      'gms-backend:test'
    ),
  /CRITICAL PROVENANCE CONFLICT.*vcs-ref/i,
  '5b. Reject conflicting vcs-ref vs revision'
);

const validLabels = {
  'org.opencontainers.image.revision': SHA_A,
  'com.gms.git-sha': SHA_A,
  'org.opencontainers.image.source': SOURCE
};

function makeValidManifest(overrides = {}) {
  return {
    manifestType: 'PRODUCTION_RELEASE',
    release: SHA_A,
    gitSha: SHA_A,
    sourceSha: SHA_A,
    ciPassedSha: SHA_A,
    buildSha: SHA_A,
    releaseSha: SHA_A,
    manifestSha: SHA_A,
    timestamp: new Date().toISOString(),
    provenance: {
      sourceShaEqualsTestedSha: true,
      testedShaEqualsBuiltSha: true,
      builtShaEqualsReleaseSha: true,
      allShasFull40Char: true
    },
    backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A, labels: validLabels },
    migrator: { image: 'ghcr.io/rahmatauliya10/gms-backend-migrator', digest: DIGEST_A, labels: validLabels },
    frontend: { image: 'ghcr.io/rahmatauliya10/gms-frontend', digest: DIGEST_A, labels: validLabels },
    ...overrides
  };
}

// 6. Digest mismatch
expectThrows(
  () =>
    validateManifestProvenance(makeValidManifest(), {
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      expectedDigests: { backend: DIGEST_A, migrator: DIGEST_B, frontend: DIGEST_A }
    }),
  /manifest\.migrator\.digest .* !== expected/i,
  '6. Reject manifest/published digest mismatch'
);

// 7. Stale release manifest
expectThrows(
  () =>
    validateManifestProvenance(
      makeValidManifest({ timestamp: new Date(Date.now() - 72 * 3600 * 1000).toISOString() }),
      { expectedSha: SHA_A, expectedSource: SOURCE, maxAgeHours: 24 }
    ),
  /Stale release manifest detected/i,
  '7a. Reject stale release manifest by age'
);
expectThrows(
  () =>
    validateManifestProvenance(
      makeValidManifest({ manifestType: 'CI_TEST_EVIDENCE' }),
      { expectedSha: SHA_A, expectedSource: SOURCE }
    ),
  /Stale or non-production manifestType/i,
  '7b. Reject non-production CI manifest reused as release proof'
);
expectThrows(
  () =>
    validateManifestProvenance(
      makeValidManifest({ ciPassedSha: SHA_B }),
      { expectedSha: SHA_A, expectedSource: SOURCE }
    ),
  /manifest\.ciPassedSha .* !== expected/i,
  '7c. Reject stale ciPassedSha mismatch'
);

// 8. Registry image provenance mismatch
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: {
        backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A }
      },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({
        Config: { Labels: { ...validLabels, 'org.opencontainers.image.revision': SHA_B, 'com.gms.git-sha': SHA_B } },
        RepoDigests: [`ghcr.io/rahmatauliya10/gms-backend@${DIGEST_A}`]
      })
    }),
  /CRITICAL PROVENANCE MISMATCH/i,
  '8a. Reject registry image label revision mismatch'
);
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: {
        backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A }
      },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({
        Config: { Labels: validLabels },
        RepoDigests: [`ghcr.io/rahmatauliya10/gms-backend@${DIGEST_B}`]
      })
    }),
  /CRITICAL REGISTRY DIGEST MISMATCH/i,
  '8b. Reject registry image RepoDigests mismatch'
);

// 8c..8g (P0-02): Fail-closed RepoDigests tests (empty, null, missing, non-array, malformed)
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: { backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A } },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({ Config: { Labels: validLabels }, RepoDigests: [] })
    }),
  /missing or empty RepoDigests/i,
  '8c. P0-02 Reject empty RepoDigests array []'
);
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: { backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A } },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({ Config: { Labels: validLabels }, RepoDigests: null })
    }),
  /missing or empty RepoDigests/i,
  '8d. P0-02 Reject null RepoDigests'
);
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: { backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A } },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({ Config: { Labels: validLabels } })
    }),
  /missing or empty RepoDigests/i,
  '8e. P0-02 Reject missing/undefined RepoDigests'
);
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: { backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A } },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({ Config: { Labels: validLabels }, RepoDigests: ['ghcr.io/rahmatauliya10/gms-backend:latest'] })
    }),
  /malformed RepoDigests entry/i,
  '8f. P0-02 Reject malformed RepoDigests entry (mutable tag instead of @sha256)'
);
expectThrows(
  () =>
    verifyPublishedDigestImages({
      refs: { backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A } },
      expectedSha: SHA_A,
      expectedSource: SOURCE,
      pullFirst: false,
      inspector: () => ({
        Config: { Labels: validLabels },
        RepoDigests: [`ghcr.io/rahmatauliya10/wrong-repo@${DIGEST_A}`]
      })
    }),
  /CRITICAL REGISTRY DIGEST MISMATCH/i,
  '8g. P0-02 Reject RepoDigests with wrong repository name'
);

// P1-01 Promotion Governance tests (monotonic release guard + registry-direct verification)
expectThrows(
  () =>
    assertPromotionNotStale({
      targetSha: SHA_B,
      currentMasterSha: SHA_A
    }),
  /not current master HEAD/i,
  '9a. P1-01 Reject promotion of older release behind master HEAD'
);
expectThrows(
  () =>
    assertPromotionNotStale({
      targetSha: SHA_B,
      currentRegistryRevision: SHA_A,
      isAncestorFn: (anc, desc) => anc === SHA_B && desc === SHA_A
    }),
  /strictly older than currently promoted stable revision/i,
  '9b. P1-01 Reject older release overwriting newer promoted registry revision'
);
expectThrows(
  () =>
    assertPromotionNotStale({
      targetSha: SHA_B,
      currentRegistryRevision: SHA_A,
      isAncestorFn: () => false
    }),
  /not an ancestor of target release/i,
  '9c. P1-01 Reject divergent non-fast-forward promotion overwrite'
);

async function runAsyncRegistryTests() {
  async function expectRejectsAsync(promiseFn, pattern, name) {
    let thrown = null;
    try {
      await promiseFn();
    } catch (err) {
      thrown = err;
    }
    assert(thrown, `FAIL [${name}]: expected async rejection matching ${pattern}, but resolved!`);
    assert(pattern.test(thrown.message), `FAIL [${name}]: expected ${pattern}, got: ${thrown.message}`);
    console.log(`  [PASS] ${name}`);
  }

  const repos = ['ghcr.io/rahmatauliya10/gms-backend', 'ghcr.io/rahmatauliya10/gms-frontend'];
  const digests = {
    'ghcr.io/rahmatauliya10/gms-backend': DIGEST_A,
    'ghcr.io/rahmatauliya10/gms-frontend': DIGEST_A
  };

  await expectRejectsAsync(
    () =>
      verifyPromotedTagsAgainstRegistry({
        repos,
        expectedSha: SHA_A,
        expectedSource: SOURCE,
        expectedDigestsByRepo: digests,
        inspector: async ({ imageRepo, tag }) => ({
          exists: true,
          digest: tag === 'stable' ? DIGEST_B : DIGEST_A,
          labels: validLabels
        })
      }),
    /CRITICAL PROMOTION DIGEST MISMATCH/i,
    '9d. P1-01 Reject direct registry :stable digest mismatch'
  );

  await expectRejectsAsync(
    () =>
      verifyPromotedTagsAgainstRegistry({
        repos,
        expectedSha: SHA_A,
        expectedSource: SOURCE,
        expectedDigestsByRepo: digests,
        inspector: async ({ tag }) =>
          tag === 'latest' ? { exists: false, digest: null, labels: {} } : { exists: true, digest: DIGEST_A, labels: validLabels }
      }),
    /does not exist after promotion/i,
    '9e. P1-01 Reject missing promoted registry tag (404)'
  );

  await expectRejectsAsync(
    () =>
      verifyPromotedTagsAgainstRegistry({
        repos,
        expectedSha: SHA_A,
        expectedSource: SOURCE,
        expectedDigestsByRepo: digests,
        inspector: async () => ({
          exists: true,
          digest: DIGEST_A,
          labels: { ...validLabels, 'org.opencontainers.image.revision': SHA_B, 'com.gms.git-sha': SHA_B }
        })
      }),
    /CRITICAL PROVENANCE MISMATCH/i,
    '9f. P1-01 Reject remote registry tag config label SHA mismatch'
  );

  const promotedOk = await verifyPromotedTagsAgainstRegistry({
    repos,
    expectedSha: SHA_A,
    expectedSource: SOURCE,
    expectedDigestsByRepo: digests,
    inspector: async () => ({
      exists: true,
      digest: DIGEST_A,
      labels: validLabels
    })
  });
  assert.strictEqual(promotedOk['ghcr.io/rahmatauliya10/gms-backend'].latest.digest, DIGEST_A);
  assert.strictEqual(promotedOk['ghcr.io/rahmatauliya10/gms-frontend'].stable.digest, DIGEST_A);

  // 9g..9i (Fase 1): Post-compensation rollback registry verification tests
  const rbSnapshot = {
    'ghcr.io/rahmatauliya10/gms-backend': {
      latest: { exists: true, digest: DIGEST_B },
      stable: { exists: true, digest: DIGEST_B }
    },
    'ghcr.io/rahmatauliya10/gms-frontend': {
      latest: { exists: false, digest: null }
    }
  };
  const rbTargets = [
    { imageRepo: 'ghcr.io/rahmatauliya10/gms-backend', tag: 'latest' },
    { imageRepo: 'ghcr.io/rahmatauliya10/gms-backend', tag: 'stable' },
    { imageRepo: 'ghcr.io/rahmatauliya10/gms-frontend', tag: 'latest' }
  ];

  await expectRejectsAsync(
    () =>
      verifyRollbackRegistryTags({
        targets: rbTargets,
        snapshot: rbSnapshot,
        inspector: async ({ tag }) => ({
          exists: true,
          digest: tag === 'stable' ? DIGEST_A : DIGEST_B,
          labels: validLabels
        })
      }),
    /CRITICAL ROLLBACK VERIFICATION FAILURE.*DIGEST_MISMATCH|registry digest/i,
    '9g. Fase1 Reject compensation rollback when :stable still points to failed new digest'
  );

  await expectRejectsAsync(
    () =>
      verifyRollbackRegistryTags({
        targets: rbTargets,
        snapshot: rbSnapshot,
        inspector: async () => ({ exists: false, digest: null, labels: {} })
      }),
    /CRITICAL ROLLBACK VERIFICATION FAILURE.*missing in registry/i,
    '9h. Fase1 Reject compensation rollback when tag is missing in registry'
  );

  const rbReport = await verifyRollbackRegistryTags({
    targets: rbTargets,
    snapshot: rbSnapshot,
    inspector: async () => ({ exists: true, digest: DIGEST_B, labels: validLabels })
  });
  assert.strictEqual(rbReport[0].status, 'REVERTED_VERIFIED');
  assert.strictEqual(rbReport[1].reverted, true);
  assert.strictEqual(rbReport[2].status, 'NEW_TAG_NO_PRIOR_DIGEST');
  console.log('  [PASS] 9i. Fase1 Compensation rollback registry verification passed cleanly.');

  // Positive local + post-publish + manifest assertions
  const localRes = verifyLocalImages({
    refs: {
      backend: 'gms-backend:test',
      migrator: 'gms-backend-migrator:test',
      frontend: 'gms-frontend:test'
    },
    expectedSha: SHA_A,
    expectedSource: SOURCE,
    inspector: () => ({ Config: { Labels: validLabels } })
  });
  assert.strictEqual(localRes.backend.labels.revision, SHA_A);

  const pubRes = verifyPublishedDigestImages({
    refs: {
      backend: { image: 'ghcr.io/rahmatauliya10/gms-backend', digest: DIGEST_A }
    },
    expectedSha: SHA_A,
    expectedSource: SOURCE,
    pullFirst: false,
    inspector: () => ({
      Config: { Labels: validLabels },
      RepoDigests: [`ghcr.io/rahmatauliya10/gms-backend@${DIGEST_A}`]
    })
  });
  assert.strictEqual(pubRes.backend.digest, DIGEST_A);

  assert.strictEqual(
    validateManifestProvenance(makeValidManifest(), {
      expectedSha: SHA_A,
      expectedCiSha: SHA_A,
      expectedBuildSha: SHA_A,
      expectedReleaseSha: SHA_A,
      expectedSource: SOURCE,
      expectedDigests: { backend: DIGEST_A, migrator: DIGEST_A, frontend: DIGEST_A }
    }),
    true
  );
  console.log('  [PASS] 10. Positive pre-publish, strict RepoDigests, manifest & registry-direct promotion verification passed.');
  console.log('==============================================================================');
  console.log('ALL P0/P1 PROVENANCE REGRESSION TESTS PASSED [SUCCESS]');
  console.log('==============================================================================');
}

runAsyncRegistryTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
