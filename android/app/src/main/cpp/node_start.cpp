#include <jni.h>
#include <node.h>

#include <cstdlib>
#include <string>
#include <vector>

namespace {

std::string ToString(JNIEnv* env, jstring value) {
    if (value == nullptr) return {};
    const char* chars = env->GetStringUTFChars(value, nullptr);
    if (chars == nullptr) return {};
    std::string result(chars);
    env->ReleaseStringUTFChars(value, chars);
    return result;
}

void SetEnv(const char* name, const std::string& value) {
    if (!value.empty()) setenv(name, value.c_str(), 1);
}

}  // namespace

// Official Node (libnode.so) has no launcher on Android: the app supplies the environment the
// Node binary would normally get from its shell, then starts the host script on this thread.
extern "C" JNIEXPORT jint JNICALL
Java_top_izuna_foliamajor_mods_FoliaNodeRuntime_startNode(
        JNIEnv* env, jclass, jstring entry, jstring modsDir, jstring dataDir,
        jstring filesDir, jstring cacheDir) {
    const std::string entryPath = ToString(env, entry);
    const std::string modsPath = ToString(env, modsDir);
    const std::string dataPath = ToString(env, dataDir);
    const std::string filesPath = ToString(env, filesDir);
    const std::string cachePath = ToString(env, cacheDir);

    SetEnv("HOME", filesPath);
    SetEnv("TMPDIR", cachePath);
    SetEnv("TMP", cachePath);
    SetEnv("TEMP", cachePath);
    SetEnv("FOLIA_MODS_DIR", modsPath);
    SetEnv("FOLIA_DATA_DIR", dataPath);
    SetEnv("FOLIA_FILES_DIR", filesPath);
    SetEnv("FOLIA_CACHE_DIR", cachePath);
    SetEnv("FOLIA_DOCUMENTS_DIR", dataPath + "/files/documents");
    SetEnv("FOLIA_DOWNLOADS_DIR", dataPath + "/files/downloads");
    SetEnv("FOLIA_MUSIC_DIR", dataPath + "/files/music");
    SetEnv("FOLIA_VIDEOS_DIR", dataPath + "/files/videos");

    std::vector<std::string> args = {"node", entryPath};
    std::vector<char*> argv;
    argv.reserve(args.size() + 1);
    for (std::string& arg : args) argv.push_back(arg.data());
    argv.push_back(nullptr);

    return node::Start(static_cast<int>(args.size()), argv.data());
}
