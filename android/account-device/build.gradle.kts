// `:account`'s tests on an Android device (a library that only has tests: nothing of it is published). Its crypto,
// encodings and requests go through the device's java.security / javax.crypto / Base64 / SecureRandom and OkHttp,
// where an Android below 13 has no Ed25519 of its own:
//   ANDROID_SERIAL=<device> ./gradlew :account-device:connectedDebugAndroidTest
// With an account server (`yoyo-account-dev --app-redirect example://account`; `adb -s <device> reverse tcp:<port> tcp:<port>`
// for its port and for its sign-in system's, both printed at its start), also the whole way against it: add
// -Pandroid.testInstrumentationRunnerArguments.accountServer=http://127.0.0.1:<port>.
plugins {
    alias(libs.plugins.android.library)
}

android {
    namespace = "com.yoyocontrol.account.device"
    // (OkHttp 5's Android part asks its users to compile against 37)
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }

    defaultConfig {
        minSdk = 26
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // the very tests `:account:test` runs on the JVM
    sourceSets["androidTest"].kotlin.directories += "../account/src/test/kotlin"

    packaging {
        resources.excludes += listOf("META-INF/versions/9/OSGI-INF/MANIFEST.MF", "META-INF/versions/*/module-info.class")
    }
}

dependencies {
    androidTestImplementation(project(":account"))
    androidTestImplementation(libs.okhttp.mockwebserver)
    androidTestImplementation(libs.kotlinx.coroutines.core)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.junit)
    androidTestImplementation(libs.junit)
}
