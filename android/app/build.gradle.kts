plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.hilt.android)
    alias(libs.plugins.ksp)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.google.services)
}

/** A release setting from Gradle properties, then the environment. Blank counts as missing. */
fun releaseValue(name: String): String? =
    ((project.findProperty(name) as? String) ?: System.getenv(name))?.takeIf { it.isNotBlank() }

// Names only: the values are secrets.
val missingReleaseValues: List<String> = ReleaseConfig.missing { releaseValue(it) }
val isTestRelease = project.findProperty("testRelease") == "true"

android {
    namespace = "net.dailyok.android"
    // Google Play requires API 36 for new apps and updates since 2026-08-31:
    // https://developer.android.com/google/play/requirements/target-sdk
    compileSdk = 36

    defaultConfig {
        applicationId = "net.dailyok.android"
        minSdk = 26
        targetSdk = 36
        // Version strategy: versionCode = MAJOR*10000 + MINOR*100 + PATCH
        // See android/RELEASE.md for details
        versionCode = 10000
        versionName = "1.0.0"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    // full:     everything, including owner onboarding and Play Billing.
    // receiver: for people accepting an invite. No billing, no paywall, no owner
    //           onboarding: see src/full and src/receiver.
    // Both use the same applicationId on purpose. They are one Play listing: the
    // full app later replaces the receiver app as an ordinary update.
    flavorDimensions += "audience"
    productFlavors {
        create("full") {
            dimension = "audience"
            isDefault = true
            proguardFile("proguard-full.pro")
        }
        create("receiver") { dimension = "audience" }
    }

    signingConfigs {
        create("release") {
            val keystorePath = releaseValue("KEYSTORE_PATH")
            val keystorePass = releaseValue("KEYSTORE_PASSWORD")
            val keyAliasValue = releaseValue("KEY_ALIAS")
            val keyPass = releaseValue("KEY_PASSWORD")

            if (keystorePath != null && keystorePass != null && keyAliasValue != null && keyPass != null) {
                storeFile = file(keystorePath)
                storePassword = keystorePass
                keyAlias = keyAliasValue
                keyPassword = keyPass
            }
        }
    }

    buildTypes {
        debug {
            buildConfigField("String", "SUPABASE_URL", "\"${project.findProperty("SUPABASE_URL_DEBUG") ?: project.findProperty("SUPABASE_URL") ?: System.getenv("SUPABASE_URL") ?: "https://your-project.supabase.co"}\"")
            buildConfigField("String", "SUPABASE_ANON_KEY", "\"${project.findProperty("SUPABASE_ANON_KEY_DEBUG") ?: project.findProperty("SUPABASE_ANON_KEY") ?: System.getenv("SUPABASE_ANON_KEY") ?: "your-anon-key"}\"")
            buildConfigField("String", "GOOGLE_WEB_CLIENT_ID", "\"${project.findProperty("GOOGLE_WEB_CLIENT_ID_DEBUG") ?: project.findProperty("GOOGLE_WEB_CLIENT_ID") ?: System.getenv("GOOGLE_WEB_CLIENT_ID") ?: ""}\"")
            buildConfigField("String", "TELEMETRY_DECK_APP_ID", "\"${project.findProperty("TELEMETRY_DECK_APP_ID") ?: System.getenv("TELEMETRY_DECK_APP_ID") ?: ""}\"")
            // The Deno edge-functions server (not Supabase's /functions/v1).
            buildConfigField("String", "EDGE_FUNCTIONS_URL", "\"${project.findProperty("EDGE_FUNCTIONS_URL_DEBUG") ?: project.findProperty("EDGE_FUNCTIONS_URL") ?: System.getenv("EDGE_FUNCTIONS_URL") ?: "https://functions.dailyok.net"}\"")
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            // With anything missing, only -PtestRelease=true gets past
            // checkReleaseConfig, and that build is always debug-signed: Play
            // rejects it, so a build with placeholder values can't be shipped.
            signingConfig = signingConfigs.getByName(if (missingReleaseValues.isEmpty()) "release" else "debug")
            buildConfigField("String", "SUPABASE_URL", "\"${releaseValue("SUPABASE_URL") ?: ReleaseConfig.PLACEHOLDER_SUPABASE_URL}\"")
            buildConfigField("String", "SUPABASE_ANON_KEY", "\"${releaseValue("SUPABASE_ANON_KEY") ?: ReleaseConfig.PLACEHOLDER_SUPABASE_ANON_KEY}\"")
            buildConfigField("String", "GOOGLE_WEB_CLIENT_ID", "\"${project.findProperty("GOOGLE_WEB_CLIENT_ID") ?: System.getenv("GOOGLE_WEB_CLIENT_ID") ?: ""}\"")
            buildConfigField("String", "TELEMETRY_DECK_APP_ID", "\"${project.findProperty("TELEMETRY_DECK_APP_ID") ?: System.getenv("TELEMETRY_DECK_APP_ID") ?: ""}\"")
            buildConfigField("String", "EDGE_FUNCTIONS_URL", "\"${project.findProperty("EDGE_FUNCTIONS_URL") ?: System.getenv("EDGE_FUNCTIONS_URL") ?: "https://functions.dailyok.net"}\"")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
        }
    }
}

val checkReleaseConfig = tasks.register("checkReleaseConfig") {
    description = "Fails when a value a real release needs is missing."
    val problem = ReleaseConfig.problem(missingReleaseValues, isTestRelease)
    doLast { if (problem != null) throw GradleException(problem) }
}

// Everything that ends in an APK or a bundle. R8 is here so the build stops
// before the slow part. Compiling and unit-testing the release variant is not.
tasks.configureEach { if (ReleaseConfig.packagesRelease(name)) dependsOn(checkReleaseConfig) }

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.ui)
    implementation(libs.androidx.ui.graphics)
    implementation(libs.androidx.ui.tooling.preview)
    implementation(libs.androidx.material3)
    implementation(libs.androidx.material.icons.extended)

    // Hilt DI
    implementation(libs.hilt.android)
    ksp(libs.hilt.compiler)
    implementation(libs.hilt.navigation.compose)

    // Room
    implementation(libs.room.runtime)
    implementation(libs.room.ktx)
    ksp(libs.room.compiler)

    // Supabase
    implementation(libs.supabase.auth)
    implementation(libs.supabase.postgrest)
    implementation(libs.supabase.realtime)
    implementation(libs.supabase.functions)
    implementation(libs.ktor.client.okhttp)

    // Navigation
    implementation(libs.navigation.compose)

    // Google Sign-In
    implementation(libs.credentials)
    implementation(libs.credentials.play.services)
    implementation(libs.google.id)

    // Security
    implementation(libs.security.crypto)
    implementation(libs.sqlcipher)

    // Firebase
    implementation(platform(libs.firebase.bom))
    implementation(libs.firebase.messaging)

    // Google Play Billing
    "fullImplementation"(libs.billing.ktx)

    // The invite token a Play install link carries
    implementation(libs.install.referrer)

    // Location Services
    implementation(libs.play.services.location)

    // WorkManager
    implementation(libs.work.runtime.ktx)
    implementation(libs.hilt.work)
    // Without this the workers' factories are never generated and none can start.
    ksp(libs.hilt.androidx.compiler)

    // Splash Screen
    implementation(libs.splashscreen)

    // Analytics
    // The SDK's POM drags in logback-classic, a server-side SLF4J backend. The SDK
    // never references it, it does not run on Android, and its duplicate
    // META-INF/INDEX.LIST entries fail resource merging. SLF4J falls back to no-op.
    implementation(libs.telemetry.deck) {
        exclude(group = "ch.qos.logback")
    }

    testImplementation(libs.junit)
    testImplementation(libs.mockk)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
    testImplementation(libs.ktor.client.mock)
    testImplementation(libs.work.testing)
    testImplementation(libs.robolectric)
    testImplementation(libs.mockk.android)
    testImplementation(libs.androidx.junit)
    testImplementation(platform(libs.androidx.compose.bom))
    testImplementation(libs.androidx.ui.test.junit4)
    testImplementation(libs.androidx.ui.test.manifest)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation(libs.androidx.ui.test.junit4)
    debugImplementation(libs.androidx.ui.tooling)
    debugImplementation(libs.androidx.ui.test.manifest)
}
