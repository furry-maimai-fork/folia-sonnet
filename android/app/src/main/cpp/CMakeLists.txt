# Folia Android native build.
#
# Builds libfolia_node.so, the JNI entry that starts the embedded official Node runtime.
# Node itself is prebuilt: jniLibs/<ABI>/libnode.so is Node 24.20.0 for arm64-v8a and its
# headers are under node/include/node (both copied from the Android reference build).
# c++_shared must be the same runtime libnode.so was linked against.
cmake_minimum_required(VERSION 3.22.1)
project(folia_node CXX)

add_library(folia_node SHARED node_start.cpp)
target_compile_features(folia_node PRIVATE cxx_std_20)

find_library(android-lib android)
find_library(log-lib log)

add_library(libnode SHARED IMPORTED)
set_target_properties(libnode PROPERTIES
    IMPORTED_LOCATION ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libnode.so)

target_include_directories(folia_node PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/node/include/node)
target_link_libraries(folia_node libnode ${android-lib} ${log-lib})
target_link_options(folia_node PRIVATE "-Wl,-z,max-page-size=16384")
