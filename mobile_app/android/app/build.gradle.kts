plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }

    namespace = "ai.velopath.roadguard"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "ai.velopath.roadguard"
        minSdk = 26
        targetSdk = 34
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Flutter 3.29 selects engine binaries but dependency AARs can still
        // advertise unsupported ABIs. Let Flutter manage split APKs itself.
        if (project.findProperty("target-platform") == "android-arm64" &&
            project.findProperty("split-per-abi") != "true"
        ) {
            ndk { abiFilters += "arm64-v8a" }
        }
    }

    packaging {
        jniLibs {
            // Compress native libraries in the distributable APK.
            useLegacyPackaging = true
            pickFirsts += listOf("**/libvelopath_engine.so", "**/libonnxruntime.so", "**/libtflite_c.so")
            keepDebugSymbols += listOf("**/libvelopath_engine.so")
        }
    }

    aaptOptions {
        noCompress += listOf("tflite", "onnx")
    }

    signingConfigs {
        create("release") {
            val keyStorePath = System.getenv("ANDROID_KEYSTORE_PATH")
            val keyStorePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
            val keyName = System.getenv("ANDROID_KEY_ALIAS")
            val keyPasswordVal = System.getenv("ANDROID_KEY_PASSWORD")

            if (keyStorePath != null && file(keyStorePath).exists()) {
                storeFile = file(keyStorePath)
                storePassword = keyStorePassword
                keyAlias = keyName
                keyPassword = keyPasswordVal
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            isDebuggable = false
            val releaseConfig = signingConfigs.getByName("release")
            signingConfig = if (releaseConfig.storeFile != null && releaseConfig.storeFile!!.exists()) {
                releaseConfig
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = false
            isShrinkResources = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

flutter {
    source = "../.."
}

// Fail closed if a plugin reintroduces proprietary Android services.
configurations.configureEach {
    resolutionStrategy.eachDependency {
        check(requested.group !in setOf("com.google.android.gms", "com.google.mlkit", "com.google.firebase")) {
            "Disallowed Android dependency: $requested"
        }
    }
}
