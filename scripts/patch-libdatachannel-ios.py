#!/usr/bin/env python3
from pathlib import Path

root = Path(__file__).resolve().parents[1] / "libdatachannel-java"

# The published arch-detect JAR embedded by this Geyser build is malformed:
# it duplicates the base binding JAR and omits LibDataChannelArchDetect.class.
# Compile the upstream class into the patched root binding so the existing
# runtime nested-JAR replacement also supplies the missing class.
arch_detect_source = root / "src/main/java/tel/schich/libdatachannel/LibDataChannelArchDetect.java"
arch_detect_source.parent.mkdir(parents=True, exist_ok=True)
arch_detect_contents = """package tel.schich.libdatachannel;

public abstract class LibDataChannelArchDetect {
    private LibDataChannelArchDetect() {}

    public static void initialize() {
        String nativePath = "/" + Platform.detectArch() + "/native/" + Platform.libraryFilename(LibDataChannel.LIB_NAME);
        System.setProperty(Platform.classPathPropertyNameForLibrary(LibDataChannel.LIB_NAME), nativePath);
        System.err.println("[JESSI NetherNet] ArchDetect entered; os.name=" + System.getProperty("os.name")
                + ", ios=" + System.getProperty("libdatachannel.ios") + ", nativePath=" + nativePath
                + ", explicitLibrary=" + System.getProperty("libdatachannel.ios.library"));
        try {
            LibDataChannel.initialize();
            System.err.println("[JESSI NetherNet] LibDataChannel.initialize() completed successfully");
        } catch (Throwable error) {
            System.err.println("[JESSI NetherNet] LibDataChannel initialization FAILED: " + error);
            error.printStackTrace(System.err);
            throw error;
        }
    }
}
"""
if arch_detect_source.exists() and arch_detect_source.read_text() != arch_detect_contents:
    raise SystemExit(f"Refusing to overwrite unexpected source: {arch_detect_source}")
arch_detect_source.write_text(arch_detect_contents)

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

# The upstream binding imports SLF4J in both classes that are initialized
# before native loading. NeoForge's JarInJar classloader does not expose the
# SLF4J API to this nested binding on iOS, so avoid this runtime dependency.
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "import org.slf4j.Logger;\nimport org.slf4j.LoggerFactory;",
    "import java.util.logging.Logger;"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/Platform.java",
    "    private static final Logger LOGGER = LoggerFactory.getLogger(Platform.class);",
    "    private static final Logger LOGGER = Logger.getLogger(Platform.class.getName());"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "import org.slf4j.Logger;\nimport org.slf4j.LoggerFactory;",
    "import java.util.logging.Logger;"
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "    private static final Logger LOGGER = LoggerFactory.getLogger(LibDataChannel.class);",
    "    private static final Logger LOGGER = Logger.getLogger(LibDataChannel.class.getName());"
)
for old, new in [
    ('LOGGER.trace("Loaded native library {} from library path", name);',
     'LOGGER.finest("Loaded native library " + name + " from library path");'),
    ('LOGGER.trace("Loading native library {} from {}", name, explicitLibraryPath);',
     'LOGGER.finest("Loading native library " + name + " from " + explicitLibraryPath);'),
    ('LOGGER.trace("Loading native library {} from {}", name, sourceLibPath);',
     'LOGGER.finest("Loading native library " + name + " from " + sourceLibPath);'),
]:
    replace_once("src/main/java/tel/schich/libdatachannel/Platform.java", old, new)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "LOGGER.error(",
    "LOGGER.severe("
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "LOGGER.warn(",
    "LOGGER.warning("
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "LOGGER.debug(",
    "LOGGER.fine("
)
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "LOGGER.trace(",
    "LOGGER.finest("
)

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
    "            String nativeLibrary = System.getProperty(\"libdatachannel.ios.library\");\n"
    "            if (nativeLibrary == null || nativeLibrary.isEmpty()) {\n"
    "                throw new UnsatisfiedLinkError(\"Missing libdatachannel.ios.library JVM property\");\n"
    "            }\n"
    "            System.err.println(\"[JESSI NetherNet] Calling System.load for \" + nativeLibrary);\n"
    "            System.load(nativeLibrary);\n"
    "            System.err.println(\"[JESSI NetherNet] System.load returned successfully\");\n"
    "        } else {\n"
    "            Platform.loadNativeLibrary(LIB_NAME, LibDataChannel.class);\n"
    "        }"
)

# Geyser explicitly calls ArchDetect.initialize() when NetherNet is enabled.
# Keep initialization in that lifecycle method instead of <clinit>, so JNI_OnLoad
# cannot re-enter a Java class whose static initialization is still in progress.
replace_once(
    "src/main/java/tel/schich/libdatachannel/LibDataChannel.java",
    "    public synchronized static void initialize() {\n",
    "    public synchronized static void initialize() {\n"
    '        System.err.println("[JESSI NetherNet] LibDataChannel.initialize entered; ios=" + Platform.isIOS() + ", loader=" + LibDataChannel.class.getClassLoader());\n',
)

p = root / "jni/src/init.cpp"
s = p.read_text()
attach_old = """    if (result == JNI_EDETACHED) {
        result = jvm->AttachCurrentThreadAsDaemon(reinterpret_cast<void**>(&env), nullptr);
        if (result == JNI_OK) {
            pthread_setspecific(thread_key, jvm);
        }
    }"""
attach_new = """    if (result == JNI_EDETACHED) {
        result = jvm->AttachCurrentThreadAsDaemon(reinterpret_cast<void**>(&env), nullptr);
        if (result == JNI_OK) {
            int tlsResult = pthread_setspecific(thread_key, jvm);
            if (tlsResult != 0) {
                fprintf(stderr, "[JESSI NetherNet JNI] ERROR: pthread_setspecific failed: %d\\\\n", tlsResult);
                fflush(stderr);
                jvm->DetachCurrentThread();
                return nullptr;
            }
        }
    }"""
if s.count(attach_old) != 1:
    raise SystemExit("init.cpp: JNI thread attachment block changed")
s = s.replace(attach_old, attach_new, 1)
if "#include <stdio.h>" not in s:
    if s.count("#include <atomic>\n") != 1:
        raise SystemExit("init.cpp: atomic include anchor changed")
    s = s.replace("#include <atomic>\n", "#include <atomic>\n#include <stdio.h>\n", 1)
if "static jint initialize_jni(JavaVM* jvm)" not in s:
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
static int thread_key_create_result = 0;
static std::atomic<bool> jvm_unloading(false);

void detach_thread(void* value);
static void create_thread_key() {
    thread_key_create_result = pthread_key_create(&thread_key, detach_thread);
}"""
    if s.count(old) != 1:
        raise SystemExit("init.cpp: global JVM declarations changed")
    s = s.replace(old, new, 1)
    start = s.index("JNIEXPORT jint JNICALL JNI_OnLoad(")
    end = s.index("\nextern \"C\" JNIEXPORT void JNICALL Java_tel_schich_libdatachannel_LibDataChannel_setLogLevelNative", start)
    replacement = """static jint initialize_jni(JavaVM* jvm) {
    fprintf(stderr, "[JESSI NetherNet JNI] initialize_jni entered; JavaVM=%p\\n", (void*)jvm);
    fflush(stderr);
    if (jvm == nullptr) {
        fprintf(stderr, "[JESSI NetherNet JNI] ERROR: JavaVM is null\\n");
        fflush(stderr);
        return JNI_ERR;
    }
    if (global_JVM == jvm && !jvm_unloading.load()) {
        fprintf(stderr, "[JESSI NetherNet JNI] JNI already initialized for this VM\\n");
        fflush(stderr);
        return JNI_VERSION;
    }

    int onceResult = pthread_once(&thread_key_once, create_thread_key);
    if (onceResult != 0 || thread_key_create_result != 0) {
        fprintf(stderr, "[JESSI NetherNet JNI] ERROR: pthread key setup failed; once=%d key=%d\n",
                onceResult, thread_key_create_result);
        fflush(stderr);
        return JNI_ERR;
    }
    global_JVM = jvm;
    jvm_unloading.store(false);
    JNIEnv* env = get_jni_env_from_jvm(jvm);
    if (env == nullptr) {
        fprintf(stderr, "[JESSI NetherNet JNI] ERROR: could not obtain JNIEnv\\n");
        fflush(stderr);
        global_JVM = nullptr;
        return JNI_ERR;
    }
    fprintf(stderr, "[JESSI NetherNet JNI] JNIEnv acquired; registering generated JNI bindings\\n");
    fflush(stderr);
    module_OnLoad(env);
    fprintf(stderr, "[JESSI NetherNet JNI] module_OnLoad returned\\n");
    fflush(stderr);
    if (env->ExceptionCheck()) {
        fprintf(stderr, "[JESSI NetherNet JNI] ERROR: generated JNI registration left a pending Java exception\\n");
        env->ExceptionDescribe();
        fflush(stderr);
        global_JVM = nullptr;
        return JNI_ERR;
    }
    const auto level = static_cast<rtcLogLevel>(call_tel_schich_libdatachannel_LibDataChannel_initialNativeLogLevel(env));
    if (env->ExceptionCheck()) {
        fprintf(stderr, "[JESSI NetherNet JNI] ERROR: Java exception while reading initial native log level\\n");
        env->ExceptionDescribe();
        fflush(stderr);
        global_JVM = nullptr;
        return JNI_ERR;
    }
    rtcInitLogger(level, &logger_callback);
    fprintf(stderr, "[JESSI NetherNet JNI] rtcInitLogger configured; entering rtcPreload\\n");
    fflush(stderr);
    rtcPreload();
    fprintf(stderr, "[JESSI NetherNet JNI] rtcPreload completed; JNI_OnLoad successful\\n");
    fflush(stderr);
    return JNI_VERSION;
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* jvm, void* reserved) {
    (void)reserved;
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__)
    ensure_thread_stack_size();
#endif
    fprintf(stderr, "[JESSI NetherNet JNI] JNI_OnLoad invoked\\n");
    fflush(stderr);
    return initialize_jni(jvm);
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
