# JNA и UniFFI работают через рефлексию.
-keep class com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }
-keep class uniffi.mostik_core.** { *; }
-dontwarn java.awt.**
