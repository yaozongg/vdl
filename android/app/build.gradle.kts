import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Mac 下载服务的令牌和地址，编译时写进 App（App 设置里也能改地址）
// VDL_PUBLIC=1 → 公开发布版：不内置令牌和地址，装好后在 App 设置里填
// VDL_STANDALONE=1 → 独立版（给朋友用）：只在手机本机下载，没有 Mac 相关设置
val standalone = System.getenv("VDL_STANDALONE") != null
val public = System.getenv("VDL_PUBLIC") != null || standalone
val token = if (public) "" else rootProject.file("../token.txt").readText().trim()
val hosts = if (public) "" else (System.getenv("VDL_HOSTS") ?: "10.10.1.118,100.65.202.48")
val ks = Properties().apply { rootProject.file("keystore.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) } }

android {
    namespace = "local.vdl"
    compileSdk = 35
    defaultConfig {
        applicationId = if (standalone) "local.vdl.lite" else "local.vdl"
        minSdk = 29          // Android 10+：存相册不需要存储权限
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
        buildConfigField("String", "TOKEN", "\"$token\"")
        buildConfigField("String", "HOSTS", "\"$hosts\"")
        buildConfigField("boolean", "STANDALONE", "$standalone")
        ndk { abiFilters += listOf("arm64-v8a") }  // 只打包 64 位 ARM，减小体积
    }
    packaging { jniLibs { useLegacyPackaging = true } }  // yt-dlp/python/ffmpeg 要从 so 目录直接执行
    signingConfigs {
        create("release") {
            storeFile = rootProject.file(ks.getProperty("storeFile", "vdl.keystore"))
            storePassword = ks.getProperty("password")
            keyAlias = "vdl"
            keyPassword = ks.getProperty("password")
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.getByName("release")
        }
    }
    buildFeatures { compose = true; buildConfig = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    val bom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(bom)
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    // 手机本机跑 yt-dlp（内置 Python、ffmpeg、QuickJS）
    implementation("io.github.junkfood02.youtubedl-android:library:0.18.1")
    implementation("io.github.junkfood02.youtubedl-android:ffmpeg:0.18.1")
}
