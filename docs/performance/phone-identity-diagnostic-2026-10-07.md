# Phone identity diagnostic — 2026-10-07

The owner reported that the review-fix Live build greets them as an unknown
visitor or asks for their name. This symptom does not by itself establish a
confidence-policy rejection: provider context delivery must also be checked.

## Evidence

- The installed and launched build is `LumiApp-Live` / `Debug-Live`, with the
  built bundle identifier verified as `com.curves.lumi.live`.
- Read-only CoreDevice file inventory at 21:53 Taipei confirms the existing
  identity database and its WAL remain present. The WAL is approximately
  125 KB, last modified on September 22. This does not establish gallery row
  counts, valid model versions, or the quality of a fresh query.
- macOS Console shows repeated `start-voice-session` failures between
  21:49:17 and 21:50:33. The fixed Realtime error code is `signaling-rejected`,
  following `credentials-ready` and `transport-connecting`. The underlying
  HTTP status and cause have not been established.
- The previous closed identity diagnostics cover factory/camera/pipeline
  failures but not the final known/unknown decision. The new diagnostic code
  makes each existing policy reason observable without logging identity data.

## Diagnostic update

One payload-free local event is emitted after the existing three-observation
policy decision. Known, no usable face, no candidates, low score, ambiguous
candidates, inconsistent observations, insufficient observations, and invalid
evidence are distinct fixed codes. No names, member IDs, similarity scores,
images, embeddings, transcripts, or credentials are included. Public port
results, thresholds, models, enrollment and gallery storage are unchanged.

RED: classification and emitted-decision tests fail before implementation.
GREEN: 47 focused tests pass; full `swift test` passes 943 Swift Testing tests
and four XCTest tests. Required unsigned Simulator build and Debug-Live phone
build succeed. Fresh physical reproduction is pending; the reported failure
has not yet been fixed or assigned a root cause.

## Fresh device observations

After the diagnostic build was installed and launched, Console records an
inconsistent-observations decision at 22:02:33. Later decisions include known
at 22:04:42, 22:04:56 and 22:06:40, plus low-score, inconsistent-observations,
and no-usable-face outcomes. These opportunistic observations are not a
controlled recognition-rate measurement. The owner confirms four distinct
enrolled people and reports the correct name on screen with no speech at all
on one known attempt. Matching failure and voice startup failure therefore
need separate diagnosis; changing thresholds cannot fix the silent known case.

A second diagnostic refinement separates HTTP 400, authorization 401/403,
rate limit 429, and provider 5xx rejection into closed codes, retaining the
generic code for all other statuses. No underlying response content enters
diagnostics. Full `swift test` passes 944 Swift Testing tests plus four XCTest
tests, and the required Simulator build succeeds. Physical rejection subtype
and recognition calibration remain pending.

At 22:16:05 the diagnostic refinement records authorization rejection at SDP
setup (then grouped 401/403). Code review also identifies a recovery gap: a
provider-rejected ephemeral credential remains cached until local expiry.
Regression tests reproduce reuse after rejection. The adapter now invalidates
only an exact HTTP-401-rejected credential, without clearing device
authorization or changing retry counts. HTTP 403 is separately classified as
`signaling-forbidden` in this repair. Full `swift test` passes 946 Swift Testing
tests plus four XCTest tests; the unsigned Simulator build succeeds. The phone
must confirm the precise rejection status and whether renewal restores speech;
this does not establish that cache reuse caused the original failure. Recognition
false rejection remains unresolved and its thresholds have not been changed.

The verified Debug-Live credential-recovery build was installed and launched
successfully at 22:28. Before a fresh speech attempt could be observed, Console
lost the phone connection and CoreDevice reported it unavailable. Speech
recovery therefore remains unconfirmed. The enrollment route (voice enrollment,
manual calibration capture, or imported photo) is also awaiting owner input.
