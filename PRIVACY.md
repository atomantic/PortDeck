# PortOS for iOS Privacy Policy

Last updated: December 27, 2026

PortOS for iOS (technical project name: PortDeck) is a companion for PortOS instances that you own and operate. ShadowPuppet, LLC does not operate a PortOS cloud service for this app and does not receive your app data.

## Data handling

- PortOS instance addresses, labels, and connection state are stored on your device.
- PortOS passwords are stored in the Apple Keychain. If you explicitly enable iCloud sync, fleet profiles and passwords are stored as synchronizable Keychain items in your iCloud account.
- Signing in to an instance creates a session token. Session tokens and Tailcat pairings stay in this device's Keychain and are never synchronized.
- Text or links you save from the share sheet wait in this device's Keychain until you send or discard them. Drafts expire after 24 hours and are erased the next time PortOS checks for drafts.
- An unsent Capture draft is kept in this device's Keychain, is never synchronized, and is deleted once it is sent or you clear it.
- A POST practice result that could not be sent is kept on your device until it is sent, you discard it, or you remove its instance.
- Responses from your instances are not written to an on-device web cache.
- Brain entries, Daily Log entries, action parameters, and other content are sent only to the PortOS instance you select.
- Dictation currently uses Apple's on-device speech recognition and sends the resulting text to the selected PortOS instance. PortOS for iOS does not retain a recording archive.
- An optional Tailcat connection is encrypted between your device and your instance. The relay named in the address you copied can observe connection metadata. That relay may be operated by Tailscale unless you configure your own.
- The app does not include advertising, third-party analytics, cross-app tracking, or a developer-operated account system.

The app includes an offline demo containing fictional data. Demo mode does not contact the network, Keychain, or iCloud.

## Your choices

You can remove a saved PortOS instance from the Fleet screen. If iCloud sync is on, its synchronized password is deleted and a record with the instance's random ID and dates remains so your other devices remove it too. The record does not keep its address or names.

You can disable iCloud synchronization from Settings at any time. This keeps copies on your device and leaves the existing iCloud copies available to your other devices. To erase those copies, remove the instances while sync is on. iOS can keep Keychain items after an app is deleted, so remove your instances before deleting the app.

Content stored by a PortOS instance is managed and deleted on that user-owned instance according to its configuration.

## Future audio support

A future opt-in feature may upload audio directly to a PortOS instance selected and operated by the user. It will not upload audio to a ShadowPuppet-operated service. This policy will be updated before that feature is released.

## Contact

For support or privacy questions, open an issue at <https://github.com/atomantic/PortDeck/issues>.
