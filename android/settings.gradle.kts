// The Android libraries: uu Link (docs/LINK.md「Kotlin / Android」), `:link` (an AAR) around the Rust core's .so files
// and the UniFFI Kotlin bindings, both from scripts/link-android.sh; the account library's device side
// (docs/ACCOUNT-LIB.md), `:account` (plain Kotlin/JVM), and `:account-device`, which runs its tests on a device.
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "yoyo-android"
include(":link", ":account", ":account-device")
