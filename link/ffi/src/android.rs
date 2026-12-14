//! Android: the app's `Context` for the parts of the network stack that ask Android through JNI (the system's DNS
//! servers, network interface details), which find it through `ndk-context`. The Kotlin library calls this once,
//! before anything else (`YoyoLink.init(context)`, android/link); without it the first endpoint aborts the process
//! ("android context was not initialized").

use std::sync::Once;

use jni::{
    JNIEnv,
    objects::{JClass, JObject},
};

static INIT: Once = Once::new();

/// `com.yoyocontrol.link.YoyoLink.initContext(Context)`: keeps a global reference to `context` (the application's)
/// for the life of the process. Later calls do nothing.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_yoyocontrol_link_YoyoLink_initContext<'local>(
    env: JNIEnv<'local>,
    _class: JClass<'local>,
    context: JObject<'local>,
) {
    INIT.call_once(|| {
        let (Ok(vm), Ok(global)) = (env.get_java_vm(), env.new_global_ref(&context)) else {
            return;
        };
        // SAFETY: a valid JavaVM and a global reference that is never deleted (leaked on purpose)
        unsafe {
            ndk_context::initialize_android_context(vm.get_java_vm_pointer().cast(), global.as_obj().as_raw().cast())
        };
        std::mem::forget(global);
    });
}
