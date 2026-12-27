# NoLiquidGlass

Generic blacklist tweak. Keep Facet's two global force Liquid Glass switches on
(`com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck`,
`com.apple.SwiftUI.IgnoreSolariumOptOut`), and inject this dylib into a
decrypted/re-signed copy of an app that crashes under forced Liquid Glass
(e.g. 猫箱 `com.parallel.odyssey`). Inside that process, reads of the two keys
via NSUserDefaults / CFPreferences return false, so that app is not forced.
No bundle ID is hardcoded; the same dylib works for any app.
