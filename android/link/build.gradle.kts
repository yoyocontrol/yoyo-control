// uu Link for Android: the generated Kotlin (src/main/kotlin, committed) + libuu_link_ffi.so for each ABI, which
// scripts/link-android.sh builds into link/target/android/jniLibs (not committed). `./gradlew :link:assembleRelease`
// → build/outputs/aar/link-release.aar.
plugins {
    alias(libs.plugins.android.library)
}

android {
    namespace = "com.yoyocontrol.link"
    compileSdk = 35

    defaultConfig {
        minSdk = 26
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets["main"].jniLibs.directories += "../../link/target/android/jniLibs"
}

// Without the .so files the AAR would build and then fail at the first call: say so at build time.
tasks.named("preBuild") {
    val so = file("../../link/target/android/jniLibs/arm64-v8a/libuu_link_ffi.so")
    doFirst {
        check(so.exists()) { "no $so: run scripts/link-android.sh build first" }
    }
}

dependencies {
    implementation("${libs.jna.get()}@aar")
    implementation(libs.kotlinx.coroutines.core)

    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.junit)
    androidTestImplementation(libs.junit)
    androidTestImplementation(libs.kotlinx.coroutines.test)
}
