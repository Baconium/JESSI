#!/usr/bin/env python3
from pathlib import Path

root = Path(__file__).resolve().parents[1] / "libdatachannel-java"

def replace_once(path, old, new):
    p = root / path
    s = p.read_text()
    count = s.count(old)
    if count == 0:
        if new in s:
            return
        raise SystemExit(f"Patch anchor not found: {path}: {old[:100]!r}")
    if count != 1:
        raise SystemExit(f"Patch anchor is ambiguous ({count} matches): {path}: {old[:100]!r}")
    p.write_text(s.replace(old, new, 1))

replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "    public static boolean isMacOS() {\n",
    "    public static boolean isIOS() {\n"
    "        String osName = System.getProperty(\"os.name\", \"\").toLowerCase();\n"
    "        return Boolean.getBoolean(\"libdatachannel.ios\") || osName.equals(\"ios\")\n"
    "                || osName.contains(\"iphone\") || osName.contains(\"ipad\");\n"
    "    }\n\n"
    "    public static boolean isMacOS() {\n"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "        } else if (isMacOS()) {\n",
    "        } else if (isIOS()) {\n"
    "            return OS.IOS;\n"
    "        } else if (isMacOS()) {\n"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "        ANDROID,\n        MACOS,",
    "        ANDROID,\n        IOS,\n        MACOS,"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    '            case MACOS: {\n                return "macos-";\n            }',
    '            case IOS: {\n                return "ios-";\n            }\n'
    '            case MACOS: {\n                return "macos-";\n            }'
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "            if (os == OS.MACOS) {",
    "            if (os == OS.MACOS || os == OS.IOS) {"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "        Platform.loadNativeLibrary(LIB_NAME, LibDataChannel.class);",
    "        if (Platform.isIOS()) {\n"
    "            initializeNative();\n"
    "        } else {\n"
    "            Platform.loadNativeLibrary(LIB_NAME, LibDataChannel.class);\n"
    "        }"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "    private static native void freeMemory(long pointer);",
    "    private static native void initializeNative();\n"
    "    private static native void freeMemory(long pointer);"
)

p = root / "jni/src/init.cpp"
s = p.read_text()
if "Java_tel_schich_libdatachannel_LibDataChannel_initializeNative" not in s:
    old = """static JavaVM* global_JVM;
static pthread_key_t thread_key;
static std::atomic<bool> jvm_unloading(false);"""
    new = """static JavaVM* global_JVM;
static pthread_key_t thread_key;
static pthread_once_t thread_key_once = PTHREAD_ONCE_INIT;
static std::atomic<bool> jvm_unloading(false);

static void create_thread_key() {
    pthread_key_create(&thread_key, detach_thread);
}"""
    # detach_thread is defined immediately below, so declare it first.
    new = """static JavaVM* global_JVM;
static pthread_key_t thread_key;
static pthread_once_t thread_key_once = PTHREAD_ONCE_INIT;
static std::atomic<bool> jvm_unloading(false);

void detach_thread(void* value);
static void create_thread_key() {
    pthread_key_create(&thread_key, detach_thread);
}"""
    if s.count(old) != 1:
        raise SystemExit("init.cpp: global JVM declarations changed")
    s = s.replace(old, new, 1)
    start = s.index("JNIEXPORT jint JNICALL JNI_OnLoad(")
    end = s.index("\nextern \"C\" JNIEXPORT void JNICALL Java_tel_schich_libdatachannel_LibDataChannel_setLogLevelNative", start)
    replacement = """static jint initialize_jni(JavaVM* jvm) {
    if (jvm == nullptr) {
        return JNI_ERR;
    }
    if (global_JVM == jvm && !jvm_unloading.load()) {
        return JNI_VERSION;
    }

    pthread_once(&thread_key_once, create_thread_key);
    global_JVM = jvm;
    jvm_unloading.store(false);
    JNIEnv* env = get_jni_env_from_jvm(jvm);
    if (env == nullptr) {
        global_JVM = nullptr;
        return JNI_ERR;
    }
    module_OnLoad(env);
    const auto level = static_cast<rtcLogLevel>(call_tel_schich_libdatachannel_LibDataChannel_initialNativeLogLevel(env));
    if (env->ExceptionCheck()) {
        global_JVM = nullptr;
        return JNI_ERR;
    }
    rtcInitLogger(level, &logger_callback);
    rtcPreload();
    return JNI_VERSION;
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* jvm, void* reserved) {
    (void)reserved;
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__)
    ensure_thread_stack_size();
#endif
    return initialize_jni(jvm);
}

extern "C" JNIEXPORT void JNICALL Java_tel_schich_libdatachannel_LibDataChannel_initializeNative(
        JNIEnv* env, jclass clazz) {
    (void)clazz;
    JavaVM* jvm = nullptr;
    if (env->GetJavaVM(&jvm) != JNI_OK || jvm == nullptr) {
        jclass exception_class = env->FindClass("java/lang/IllegalStateException");
        if (exception_class != nullptr) {
            env->ThrowNew(exception_class, "Unable to resolve JavaVM for libdatachannel initialization");
        }
        return;
    }
    if (initialize_jni(jvm) != JNI_VERSION && !env->ExceptionCheck()) {
        jclass exception_class = env->FindClass("java/lang/IllegalStateException");
        if (exception_class != nullptr) {
            env->ThrowNew(exception_class, "Unable to initialize libdatachannel JNI bridge");
        }
    }
}
"""
    s = s[:start] + replacement + s[end:]
    s = s.replace("    JNIEnv* env = get_jni_env();\n    module_OnUnload(env);", "    JNIEnv* env = get_jni_env_from_jvm(jvm);\n    module_OnUnload(env);")
    p.write_text(s)

p = root / "jni/CMakeLists.txt"
s = p.read_text()
if "LIBDATACHANNEL_JNI_IOS" not in s:
    s = s.replace(
        "project(libdatachannel_jni C CXX)\n",
        "project(libdatachannel_jni C CXX)\n\n"
        "set(LIBDATACHANNEL_JNI_IOS OFF)\n"
        "if(CMAKE_SYSTEM_NAME STREQUAL \"iOS\")\n"
        "    set(LIBDATACHANNEL_JNI_IOS ON)\n"
        "    set(BUILD_SHARED_LIBS OFF CACHE BOOL \"Build static dependencies for iOS\" FORCE)\n"
        "    set(OPENSSL_USE_STATIC_LIBS ON CACHE BOOL \"Use static OpenSSL for iOS\" FORCE)\n"
        "endif()\n"
    )
    s = s.replace(
        "add_library(datachannel-java SHARED\n",
        "set(LIBDATACHANNEL_JAVA_LIBRARY_TYPE SHARED)\n"
        "if(LIBDATACHANNEL_JNI_IOS)\n"
        "    set(LIBDATACHANNEL_JAVA_LIBRARY_TYPE STATIC)\n"
        "endif()\n\n"
        "add_library(datachannel-java ${LIBDATACHANNEL_JAVA_LIBRARY_TYPE}\n"
    )
    marker = "target_link_libraries(datachannel-java PRIVATE datachannel-static)\n"
    archive = marker + """if(LIBDATACHANNEL_JNI_IOS)
    set(LIBDATACHANNEL_JAVA_IOS_ARCHIVE "${CMAKE_CURRENT_BINARY_DIR}/libLibDataChannelJava.a")
    set(LIBDATACHANNEL_JAVA_IOS_ARCHIVES
        "$<TARGET_FILE:datachannel-java>"
        "$<TARGET_FILE:datachannel-static>"
    )
    set(LIBDATACHANNEL_JAVA_IOS_DEPENDENCY_TARGETS datachannel-java datachannel-static)
    foreach(candidate_target IN ITEMS usrsctp juice-static srtp2 OpenSSL::SSL OpenSSL::Crypto ZLIB::ZLIB)
        if(TARGET ${candidate_target})
            list(APPEND LIBDATACHANNEL_JAVA_IOS_ARCHIVES "$<TARGET_FILE:${candidate_target}>")
            list(APPEND LIBDATACHANNEL_JAVA_IOS_DEPENDENCY_TARGETS ${candidate_target})
        endif()
    endforeach()
    add_custom_command(
        OUTPUT "${LIBDATACHANNEL_JAVA_IOS_ARCHIVE}"
        COMMAND xcrun libtool -static -o "${LIBDATACHANNEL_JAVA_IOS_ARCHIVE}" ${LIBDATACHANNEL_JAVA_IOS_ARCHIVES}
        DEPENDS ${LIBDATACHANNEL_JAVA_IOS_DEPENDENCY_TARGETS}
        VERBATIM
    )
    add_custom_target(datachannel-java-ios-archive ALL
        DEPENDS "${LIBDATACHANNEL_JAVA_IOS_ARCHIVE}"
    )
endif()
"""
    if s.count(marker) != 1:
        raise SystemExit("CMakeLists.txt: JNI link marker changed")
    s = s.replace(marker, archive, 1)
    # The pinned upstream JNI CMake enables Release IPO/LTO. Apple clang then
    # emits LLVM bitcode wrapper objects into the static archive; Xcode 27's
    # XCFramework packager cannot classify those archive members. Keep normal
    # native arm64 Mach-O objects for the iOS static library.
    old_ipo = "    if(ipo_supported)\n"
    new_ipo = '    if(ipo_supported AND NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")\n'
    if old_ipo in s:
        s = s.replace(old_ipo, new_ipo, 1)
    elif new_ipo not in s:
        raise SystemExit("CMakeLists.txt: IPO/LTO condition changed")

    p.write_text(s)

p = root / "jni/conanfile.py"
s = p.read_text()
if '"iOS"' not in s:
    s = s.replace('    "Android",\n', '    "Android",\n    "iOS",\n')
    s = s.replace('        self.options["openssl"].shared = f"{self.settings.os}" not in statically_linked_platforms\n',
                  '        self.options["openssl"].shared = f"{self.settings.os}" not in statically_linked_platforms\n'
                  '        self.options["openssl"].no_apps = True\n')
    p.write_text(s)

print("Applied iOS JNI compatibility patch to the pinned EduGeyser source.")
