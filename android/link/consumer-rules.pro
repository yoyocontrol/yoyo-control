# What an app's R8 must keep for uu Link: JNA finds the native side by reflection (Structure fields, Callback
# methods, its own classes from native code), and the generated bindings' callbacks and structures are reached the
# same way.
-dontwarn java.awt.**
-keep class com.sun.jna.** { *; }
-keepclassmembers class * extends com.sun.jna.** { public *; }
-keep class com.yoyocontrol.link.** { *; }
