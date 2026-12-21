/*
 * Link anchor for the iOS libdatachannel JNI static archive.
 *
 * The iOS archive is force-loaded into JessiWorkerCore.framework.
 * The worker JVM loads that framework binary with System.load(), which
 * invokes JNI_OnLoad through the normal JVM native-library lifecycle.
 */
typedef struct JavaVM_ JavaVM;
typedef int jint;

extern jint JNI_OnLoad(JavaVM *vm, void *reserved);
typedef jint (*JessiJNIOnLoadFunction)(JavaVM *vm, void *reserved);

__attribute__((used, visibility("default")))
JessiJNIOnLoadFunction jessi_libdatachannel_jni_link_anchor(void) {
    return &JNI_OnLoad;
}
