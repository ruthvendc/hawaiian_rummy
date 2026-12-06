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
- Deleting a personal game removes its associated rounds and scores from the local records.

## Requirements

- macOS with Xcode 26.5 or later
- iOS 26.5 or later

## Run the App

1. Clone this repository.
2. Open `hawiian_rummy_scorekeeper/hawiian_rummy_scorekeeper.xcodeproj` in Xcode.
3. Select an iPhone simulator or connected iPhone.
4. Press **Run** (`⌘R`).

## Groups CloudKit Configuration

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

### Production pending

1. After approval, deploy the CloudKit schema to Production. Confirm public `GroupV1` has the same read-only client permissions as Development. Create the same marker in the Production Public database’s `_defaultZone` and set `name` to `Production`. Create it separately because schema deployment copies record types, fields, and indexes while Development records stay in Development. [Apple CloudKit schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
2. Refresh the App Store distribution profile to authorize `InProcessShareAccessRequests`. Verify that the exported build carries that value and the signed `com.apple.developer.icloud-container-environment` entitlement is `Production` for the existing container.
3. After upload approval, run one TestFlight acceptance session. Confirm an in-place upgrade preserves existing personal history and can save a new personal score. Use a disposable Production group to verify invitation delivery on cold launch and while the app is running, then save one shared hand offline and confirm it syncs to both accounts after reconnecting.
4. Before App Store submission, reconcile the [repository privacy policy](hawiian_rummy_scorekeeper/privacy/PRIVACY.md) and App Store Connect privacy answers with personal iCloud sync and Groups sharing. [Apple App Store privacy details](https://developer.apple.com/app-store/app-privacy-details/)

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
