// The UniFFI bindings generator for the other languages (Kotlin), built for the host (scripts/link-android.sh runs
// `generate --library` on the built library).
fn main() {
    uniffi::uniffi_bindgen_main()
}
