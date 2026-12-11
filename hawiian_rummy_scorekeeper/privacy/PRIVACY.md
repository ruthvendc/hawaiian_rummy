# Privacy Policy

## Hawaiian Rummy Scorekeeper

Hawaiian Rummy Scorekeeper stores the information you enter to keep score. The app works without a separate Hawaiian Rummy account. Personal iCloud sync and Groups use your Apple Account.

## Personal games

Personal player names, games, rounds, and scores are stored on your device. When iCloud is available for the app, this information syncs through your private iCloud database so you can use it on your devices. Group participants do not receive your personal history. If you choose to copy a personal player into a group roster, their display name is copied as a separate group entry.

## Group games and sharing

Apple CloudKit stores and syncs group names, member display names, rosters, games, scores, and records used to coordinate membership and scoring. The group owner approves participants and can see the name Apple provides with an access request, when available. Approved participants can see the shared roster and game history, including the player names recorded for those games. The app can keep local copies and save pending score changes on your device so you can resume scoring when your connection returns.

Groups are intended for people you trust. The app limits scoring to the assigned scorekeeper, stops scoring edits after a group game is completed, and reserves management actions for the group owner. CloudKit grants approved participants shared-write access, which is broader than the roles the app applies. Approve people you trust with the group's shared information.

## Developer access and other services

The app uses Apple iCloud and CloudKit for sync and sharing. It has no developer-operated server or administrative feature for reading your personal or group games. The developer can see group information if they are a participant in that group. The developer also receives any information you choose to send when you contact support. The app includes no advertising, tracking, third-party analytics, or analytics SDKs.

## Deletion and retention

- You can delete personal games and their scores in the app. Retiring a personal player keeps their history. The app offers permanent removal of retired players and associated history through a separate confirmation flow. Synced deletions can take time to reach other devices. The app can retain deletion receipts to prevent older synced records from reappearing.
- Group owners can remove participants or delete games or the group. Leaving a group or losing access does not erase its shared history. Cancelling a game keeps its shared record. A successfully deleted game leaves a minimal deletion marker and receipt so older updates cannot recreate it. If a game is too large for CloudKit to delete in one operation, the app reports the failure and retains the game.
- Offline group caches and pending scores can remain on a device until the app refreshes or resolves the saved changes. Deleting shared information cannot remove independent copies other people already made.

## Contact

If you have any questions about this Privacy Policy, you can contact:

**David Ruthven**  
ruthvendc@gmail.com
