/*
 * Link anchor for the iOS libdatachannel JNI static archive.
 *
 * The iOS archive is designed for static linking. Referencing JNI_OnLoad
 * keeps the archive's JNI bootstrap object in the JESSI executable. The
 * Java-side LibDataChannel.initializeNative() entry point then initializes
 * the native module against the active JVM.
 */
typedef struct JavaVM_ JavaVM;
typedef int jint;

extern jint JNI_OnLoad(JavaVM *vm, void *reserved);
typedef jint (*JessiJNIOnLoadFunction)(JavaVM *vm, void *reserved);

__attribute__((used, visibility("default")))
JessiJNIOnLoadFunction jessi_libdatachannel_jni_link_anchor(void) {
    return &JNI_OnLoad;
}
