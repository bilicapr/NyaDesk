# NyaDesk Android ProGuard / R8 Rules

# Keep JNI native bridge methods, callback receivers, and AppContainer reflective wiring targets
-keep class com.nyadesk.android.net.** { *; }
-keep class com.nyadesk.android.controller.DefaultControllerSessionManager {
    public <init>(...);
}
-keep class com.nyadesk.android.host.DefaultHostSessionManager {
    public <init>(...);
}

# Keep kotlinx.serialization models
-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt
-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.nyadesk.android.core.**$$serializer { *; }
-keepclassmembers class com.nyadesk.android.core.** {
    *** Companion;
}
-keepclasseswithmembers class com.nyadesk.android.core.** {
    kotlinx.serialization.KSerializer serializer(...);
}
