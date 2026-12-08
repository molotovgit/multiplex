allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

// The app's own Android libraries. They are added here rather than in
// app/build.gradle.kts so they need no Android DSL accessors.
project(":app") {
    pluginManager.withPlugin("com.android.application") {
        // Pairing: Google's code scanner reads a QR code without the app
        // needing the camera permission (Play services shows its own screen).
        dependencies.add("implementation", "com.google.android.gms:play-services-code-scanner:16.1.0")
        // Google's page scanner, for photographing text that a computer then reads.
        dependencies.add("implementation", "com.google.android.gms:play-services-mlkit-document-scanner:16.0.0")
    }
}
