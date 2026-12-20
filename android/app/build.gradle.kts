import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The ABIs this project ships. All three by default — a normal or universal
// build is unaffected, and nothing is permanently dropped.
//
// A single build can narrow this, without editing anything, by supplying the
// `fetchyAbi` Gradle property (comma-separated values are accepted). Pass it
// to Gradle directly; `flutter build apk` does not forward `-P` flags, and the
// ORG_GRADLE_PROJECT_fetchyAbi environment variable did not reach the build
// through it either (the 1.0.0 arm64 APK came out with all three ABIs). The
// arm64-v8a-only release APK is built with, from android/:
//
//   ./gradlew :app:assembleRelease -PfetchyAbi=arm64-v8a -Ptarget-platform=android-arm64
//
// Output: build/app/outputs/apk/release/app-release.apk. Check the result
// with `aapt2 dump badging` (native-code must list arm64-v8a alone).
//
// This exists because `--target-platform android-arm64` only narrows
// Flutter's own libflutter.so/libapp.so; the native payloads that come from
// dependency AARs (FFmpeg, Python, QuickJS) are packaged according to
// abiFilters, so without this they ship for every listed ABI regardless.
val defaultAbis = listOf("arm64-v8a", "armeabi-v7a", "x86_64")
val supportedAbis: List<String> =
    (project.findProperty("fetchyAbi") as String?)
        ?.split(',')
        ?.map { it.trim() }
        ?.filter { it.isNotEmpty() }
        ?.takeIf { it.isNotEmpty() }
        ?: defaultAbis

// Release signing credentials, kept out of version control (android/.gitignore
// excludes both key.properties and *.jks). Android permanently ties an app's
// identity to its signing key: an update signed with a different key is
// refused outright, so this keystore and its password must be backed up and
// never regenerated once a release has been published.
//
// Absent on a machine that has not been set up for release signing — the
// release build type then falls back to debug signing so ordinary local
// builds still work.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        keystorePropertiesFile.inputStream().use { load(it) }
    }
}
val hasReleaseSigning = keystoreProperties.getProperty("storeFile") != null

android {
    namespace = "com.example.fetchy"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    defaultConfig {
        // The app's identity on a device and with Google. Not a "com.example"
        // id: Google refuses to register those, and since 2026 an
        // unregistered developer's APK can hang in the installer while
        // Android's developer verifier checks it. Changing this makes a
        // different app: it cannot update over an install of the old id
        // (com.example.fetchy, versions up to 1.0.0+2).
        //
        // `namespace` above stays com.example.fetchy on purpose. It only
        // names the Kotlin package and the generated R class; nothing outside
        // the APK sees it, and every runtime lookup uses the real package
        // name (context.packageName, the manifest's ${applicationId}).
        applicationId = "com.bywzn.fetchy"

        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion

        versionCode = flutter.versionCode
        versionName = flutter.versionName

        ndk {
            abiFilters += supportedAbis
        }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = true

            // youtubedl-android's ffmpeg/python artifacts ship their
            // bundled binaries as libffmpeg.zip.so / libpython.zip.so — a
            // zip archive under a .so name, not real native code — so AGP's
            // release-build debug-symbol stripping (llvm-strip) can fail
            // against them with "not recognized as a valid object file".
            // This tells AGP to package these two files exactly as they
            // are rather than attempting to strip them; every other
            // library is unaffected and still gets stripped normally.
            keepDebugSymbols += setOf(
                "**/libffmpeg.zip.so",
                "**/libpython.zip.so"
            )

            // When a single build narrows the ABI set (see supportedAbis),
            // drop the others here. defaultConfig.ndk.abiFilters does not
            // filter native libraries that arrive from dependency AARs —
            // FFmpeg, Python and QuickJS all do — so they survive the
            // jniLibs merge and only packaging excludes remove them.
            //
            // With no override this subtraction is empty, so an ordinary
            // build packages all three ABIs exactly as before.
            (defaultAbis - supportedAbis.toSet()).forEach { abi ->
                excludes += "lib/$abi/**"
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = rootProject.file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    // Unit tests touch android.util.Log in failure paths only; returning
    // defaults keeps those paths testable instead of throwing "not mocked".
    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    buildTypes {
        release {
            // Falls back to debug signing only when no keystore is configured
            // on this machine. A published build must always use the release
            // key — see the note above.
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    implementation("io.github.junkfood02.youtubedl-android:library:0.18.1")

    // JVM unit tests only (src/test) — never packaged into the APK. org.json
    // is the real implementation: the android.jar used for unit tests only
    // carries stubs, and the extraction-reuse rules parse info dicts with it.
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")

    // LGPL-3.0, arm64-v8a only. Merge is unavailable on other ABIs;
    // direct and audio-only downloads remain supported there.
     implementation("io.github.junkfood02.youtubedl-android:ffmpeg:0.18.1")

    // Connected Accounts/Sessions: Keystore-backed encryption at rest for
    // locally-imported cookie sessions. Deliberately the smallest official
    // library that provides this — no bespoke crypto, no large dependency.
    implementation("androidx.security:security-crypto:1.1.0")

    // Easy Connect: launches third-party login in a real browser (Custom
    // Tabs) instead of an embedded WebView, per Android's own guidance for
    // third-party authentication. See SessionsChannelHandler.
    implementation("androidx.browser:browser:1.10.0")

    // Download Location (custom folder): reads/writes into a
    // user-granted Storage Access Framework tree via DocumentFile,
    // without constructing raw filesystem paths. See
    // com.example.fetchy.storage.
    implementation("androidx.documentfile:documentfile:1.0.1")
}

flutter {
    source = "../.."
}