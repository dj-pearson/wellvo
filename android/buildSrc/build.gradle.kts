plugins {
    java
}

repositories {
    mavenCentral()
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}

// Gradle builds buildSrc before anything else but doesn't run its tests, so
// `./gradlew test` would skip them.
tasks.jar { dependsOn(tasks.test) }
