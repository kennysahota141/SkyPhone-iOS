# Put your own build on TestFlight

Needs a paid Apple Developer membership. No Mac needed: GitHub's hosted Mac builds the app.

## 1. Test the build first

**Actions → Build for TestFlight → Run workflow**, with upload left off. This needs no Apple keys.

## 2. Register the app IDs

At developer.apple.com → Certificates, Identifiers & Profiles → Identifiers, add three
App IDs (type: App). If a bundle ID is taken, choose another base name and save it as the
repository **variable** `IOS_BUNDLE_ID`.

| Bundle ID | Turn on |
|---|---|
| `com.hxppy.skyphone` | Network Extensions, Time Sensitive Notifications |
| `com.hxppy.skyphone.tunnel` | Network Extensions |
| `com.hxppy.skyphone.activity` | nothing extra |

## 3. Create the app

At appstoreconnect.apple.com → Apps → **+** → New App: iOS, any free name, bundle ID `com.hxppy.skyphone`.

## 4. Make an API key

App Store Connect → Users and Access → Integrations → App Store Connect API → Team Keys.
Create a key with the **Admin** role, which cloud signing needs. The `.p8` file downloads only once.

## 5. Save the secrets on GitHub

In your repository: Settings → Secrets and variables → Actions → New repository secret.

| Secret | Value |
|---|---|
| `APPLE_TEAM_ID` | 10-character Team ID from your Apple membership page |
| `ASC_KEY_ID` | Key ID |
| `ASC_ISSUER_ID` | Issuer ID shown above the key list |
| `ASC_KEY_P8` | Everything in the `.p8` file, including the BEGIN and END lines |

Never commit these or paste them into a chat. Revoke the key in App Store Connect if it leaks.

## 6. Upload and install

Run the workflow again with upload on. When Apple finishes processing, add yourself under
TestFlight → Internal Testing, then install from the TestFlight app on your iPhone.
