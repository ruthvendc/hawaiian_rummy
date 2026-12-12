# Hawaiian Rummy Scorekeeper

Hawaiian Rummy Scorekeeper is a native iPhone app for keeping a family Hawaiian Rummy game moving. It was created as a tribute to “Purple Grammy” and the family tradition she inspired.

The app keeps score across the game’s seven hands, makes the current objective easy to see, and remembers game history locally on the device.

## Features

- Create a game with two or more saved players.
- Choose players in the same order you want to enter their scores.
- Keep score through all seven hands of Hawaiian Rummy.
- See each hand’s objective and number of cards at a glance.
- Enter and correct scores for previous hands.
- Track round standings and overall game standings; the lowest score always wins.
- Play multiple rounds in a game, then end the game when the table decides.
- Review round-by-round score matrices and final standings.
- Keep reusable player profiles for future games.
- View family records, including game wins, round wins, best rounds, streaks, and the Level 7 record.
- Keep Screen On prevents Auto-Lock while actively scorekeeping.
- Supports Light Mode, Dark Mode, Dynamic Type, and VoiceOver-friendly labels.

## Game Rules Included

The scorekeeper includes these seven hands:

| Hand | Cards | Objective |
| --- | ---: | --- |
| 1 | 7 | 2 Sets |
| 2 | 8 | 1 Run · 1 Set |
| 3 | 9 | 2 Runs |
| 4 | 10 | 3 Sets |
| 5 | 11 | Run of 7 · 1 Set |
| 6 | 12 | 2 Runs · 1 Set |
| 7 | 12 | 2 Sets · 1 Run · No Discards |

All scores are non-negative whole numbers. Lower cumulative scores are better. Ties are shared.

## Privacy

Hawaiian Rummy Scorekeeper is local-first.

- Personal games, scores, and players use SwiftData on the device and sync through the player's private iCloud database.
- Groups uses Apple CloudKit to share group rosters, games, and scores with approved members.
- The app has no separate account system, developer-operated backend, analytics, or advertising.
- Deleting a personal game removes its rounds and scores, with iCloud reconciling the deletion across the player's devices. See the [privacy policy](hawiian_rummy_scorekeeper/privacy/PRIVACY.md) for storage, sharing, and deletion details.

## Requirements

- macOS with Xcode 26.5 or later
- iOS 26.5 or later

## Run the App

1. Clone this repository.
2. Open `hawiian_rummy_scorekeeper/hawiian_rummy_scorekeeper.xcodeproj` in Xcode.
3. Select an iPhone simulator or connected iPhone.
4. Press **Run** (`⌘R`).

## Groups CloudKit Configuration

### Trusted group access

The product owner accepted the trusted group model for the initial release in Phase 6B.1. CloudKit controls access to the private share. The owner approves membership, and approved participants are granted CloudKit shared-write access. That access can modify or delete records included in the share, subject to CloudKit's share protections. Invite and approve people you trust with group data. [Apple CKShare permissions](https://developer.apple.com/documentation/cloudkit/ckshare)

The app verifies membership and enforces the assigned scorekeeper role, owner-only management, scorekeeper reassignment restrictions, and read-only scoring after a game is completed. It also enforces version checks, authorized journal replay and receipt reconciliation, safe conflict review and discard, and authorization and cache isolation for Group Records. These rules apply to operations performed through the app. CloudKit enforces share access and the conditional atomic writes the app requests. It does not independently enforce the app's scorekeeper role or completed-game scoring rules.

### Large group game deletion

Permanent deletion of a single Group game is atomic. It removes the game's round records and previous mutation receipts, writes a minimal tombstone and deletion receipt, and checks the owner share in the same operation. When CloudKit rejects the batch for size, the app reports the limit and the game stays intact.

With seven scored hands in each round, a completed game uses `9 × rounds + 4` items in its delete request. For `R` rounds, the request deletes `R` round records and receipts for `7R` hand saves, `R − 1` round advances, creation, and completion. It also saves the tombstone, deletion receipt, and owner share. Each extra correction or reassignment adds another receipt. Under Apple's guideline of 400 items per operation, 44 full rounds with no extra mutations reach the guideline and 45 exceed it. For a completed 10-round game, 307 extra mutations would take the request past 400 items. CloudKit also limits request size and can change its limits. This is an accepted initial-release limitation for unusually long or heavily edited games. Revisit it if ordinary use approaches those counts. [Apple CloudKit request limits](https://developer.apple.com/documentation/cloudkit/ckerror/limitexceeded)

### Development completed

The app owner configured the marker below in CloudKit Console and reported that the immediate Development acceptance check passed on his physical iPhone using the implementation from commit `68f8bdfe4684482cccf5f79f7f5696a355318bc2`.

| Setting | Development value |
| --- | --- |
| Container | `iCloud.com.davidruthven.hawiian-rummy-scorekeeper` |
| Environment | Development |
| Database | Public |
| Zone | `_defaultZone` |
| Record type | `GroupV1` |
| Record name | `HawaiianRummy-Groups-Environment-v1` |
| String field `name` | `Development` |

Public `GroupV1` permissions are Read only for `_world`. Create, Read, and Write are ungranted for `_icloud` and `_creator`. All other record-type permissions were left unchanged. Manage the marker through CloudKit Console. These grants apply to the public marker. Real groups use separate records in private and shared zones. [Apple CloudKit schema permissions](https://developer.apple.com/documentation/cloudkit/integrating-a-text-based-schema-into-your-workflow)

Groups verifies the environment selected by the signed app before opening its local groups data or starting replay. Each new or re-signed executable needs one successful online verification. Personal scoring remains available when Groups verification is unavailable. Production uses separate storage for its group cache, invitations, membership denials, and scoring journal.

### Test devices and fixtures

The app owner's wife's iPad is no longer available for development testing. Use his iPhone and Xcode simulator for routine UI testing. Final Production acceptance across two iCloud accounts requires a suitable second physical device or a TestFlight participant using a separate account.

Use disposable Groups data for new tests. Preserve the original `Game-Verification-3B1` conflict from November 28, 2026 at 12:52 PM, along with existing app installations and journals.

### Production release checklist

- [x] Deploy the CloudKit Development schema to Production.
- [x] Create and retrieve the Production environment marker in CloudKit Console. Record `HawaiianRummy-Groups-Environment-v1` is a `GroupV1` record in the Production Public database’s `_defaultZone`, with String field `name` set to `Production`.
- [x] Verify Production public `GroupV1` permissions in CloudKit Console. Only `_world` has Read. Neither `_icloud` nor `_creator` has a grant on this record type.
- [x] Verify Apple Distribution signing and App Store provisioning on the prior local export, including the Production CloudKit environment and `InProcessShareAccessRequests`. Recheck the effective signed entitlements on the final 2.0 export.
- [x] Complete invitation presentation and manual acceptance. The native **Share Invitation** action shares the original iCloud URL and includes the group name and descriptive message. Messages controls the received link card.
- [ ] Prepare the final 2.0 TestFlight candidate. This checkout is at build 8. Increment to build 9 in Xcode, archive and verify the signed artifact, then obtain upload approval.
- [ ] Run the Production TestFlight smoke test after upload. Confirm an in-place upgrade preserves personal history and can save a new personal score. With a disposable Production group and two separate Apple Accounts, verify invitation delivery on cold launch and while the app is running, complete owner approval, then save one shared hand offline and confirm it syncs to both accounts after reconnecting.
- [ ] Before App Store submission, confirm and publish the updated repository privacy policy and review the App Store Connect privacy answers against the app's actual data practices. Distribution and publication require separate approval. [Repository privacy policy](hawiian_rummy_scorekeeper/privacy/PRIVACY.md) · [Apple App Store privacy details](https://developer.apple.com/app-store/app-privacy-details/)

## Project Structure

```text
hawiian_rummy_scorekeeper/
├── DesignSystem/    Theme colors and reusable UI components
├── Models/          SwiftData game, round, player, and score models
├── Services/        Game rules and screen-awake coordination
└── Views/           SwiftUI screens and reusable scorecard views
```

## Family Legacy

The app is intentionally focused on one thing: making it easy for family and friends to spend less time managing scores and more time playing together.
