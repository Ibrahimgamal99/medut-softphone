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
// file_picker 11 leaves its Kotlin to AGP 9's built-in Kotlin, which this
// project keeps off (android.builtInKotlin=false in gradle.properties) for the
// plugins that apply the Kotlin plugin themselves. Apply it for file_picker too.
subprojects {
    if (name == "file_picker") {
        plugins.withId("com.android.library") { apply(plugin = "org.jetbrains.kotlin.android") }
        // Its Java targets 17; Kotlin must match.
        tasks.withType(org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile::class.java).configureEach {
            compilerOptions.jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
