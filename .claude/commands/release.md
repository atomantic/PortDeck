# Release to TestFlight

Build, archive, and upload to TestFlight locally.

## Instructions

1. **Pre-flight checks**:
   - Run `xcodebuild test` to ensure all tests pass
   - Run `git status` to ensure working tree is clean (no uncommitted changes)
   - If there are uncommitted changes, ask the user to commit first

2. **Run the deploy script**:
   - Execute `./deploy.sh` from the project root
   - This will: increment build number, regenerate Xcode project, run tests, archive, export IPA, and upload to TestFlight
   - If tests already passed in this session, the user may want `./deploy.sh --skip-tests`

3. **Monitor the upload**:
   - Watch for "UPLOAD SUCCEEDED" in the output
   - If you see "Checksums do not match" errors, the upload is retrying due to network issues — wait or suggest the user retry later
   - If you see "UPLOAD FAILED", check the error message for validation issues (missing Info.plist keys, etc.)

4. **Post-upload**:
   - The deploy script restores tracked project metadata after upload and waits for Apple processing; it does not commit or push
   - Inform the user the build should appear in TestFlight within 5-10 minutes
   - Provide the TestFlight link: https://appstoreconnect.apple.com/teams/69a6de6e-c0f9-47e3-e053-5b8c7c11a4d1/apps/6792223291/testflight

5. **If deploy.sh doesn't exist or .env is missing**:
   - Create `.env` from `.env.example`
   - The API key is at `~/Library/Mobile Documents/com~apple~CloudDocs/AppDev/AuthKey_DLJTLUDW5X.p8`
   - See the `ios-app-store-connect-setup` skill for full setup details
