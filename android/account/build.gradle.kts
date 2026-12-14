// The account library's device side (docs/ACCOUNT-LIB.md「一部设备登几个账号」): the account server's API for an app
// that keeps its own sign-ins, plain Kotlin/JVM (no Android classes), so an app's Android and JVM modules can both use
// it. `./gradlew :account:test` runs its tests on this computer's JVM; `:account-device` runs the same tests on a device.
plugins {
    alias(libs.plugins.kotlin.jvm)
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        allWarningsAsErrors.set(true)
    }
}

dependencies {
    api(libs.okhttp)
    api(libs.kotlinx.serialization.json)
    implementation(libs.kotlinx.coroutines.core)
    implementation(libs.bouncycastle)

    testImplementation(libs.junit)
    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.kotlinx.coroutines.core)
}

tasks.test {
    // the test against a real account server runs only when given one (AccountServerLiveTest)
    providers.environmentVariable("ACCOUNT_SERVER_URL").orNull?.let { systemProperty("accountServer", it) }
    testLogging { events("passed", "skipped", "failed") }
}
