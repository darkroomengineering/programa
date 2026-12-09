# Preserve kotlinx.serialization wire models and custom serializers
-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt

-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}

-keep,includedescriptorclasses class com.darkroom.programa.wire.**$$serializer { *; }
-keepclassmembers class com.darkroom.programa.wire.** {
    *** Companion;
}
-keepclasseswithmembers class com.darkroom.programa.wire.** {
    kotlinx.serialization.KSerializer serializer(...);
}
