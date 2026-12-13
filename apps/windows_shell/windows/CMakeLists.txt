# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(pokrov_windows LANGUAGES CXX)

include(CTest)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "pokrov_windows")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd4100)
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
  if(MSVC)
    get_target_property(POKROV_TARGET_TYPE ${TARGET} TYPE)
    if(POKROV_TARGET_TYPE MATCHES "EXECUTABLE|SHARED_LIBRARY|MODULE_LIBRARY")
      target_link_options(${TARGET} PRIVATE
        "$<$<OR:$<CONFIG:Release>,$<CONFIG:Profile>>:/Brepro>")
    endif()
  endif()
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

add_subdirectory("service")
# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)
install(TARGETS pokrov_service RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
if(EXISTS "${NATIVE_ASSETS_DIR}")
  install(DIRECTORY "${NATIVE_ASSETS_DIR}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

set(POKROV_RUNTIME_DIR
  "${CMAKE_CURRENT_SOURCE_DIR}/runner/resources/runtime")
foreach(POKROV_RUNTIME_FILE pokrov-core.dll libcronet.dll)
  if(EXISTS "${POKROV_RUNTIME_DIR}/${POKROV_RUNTIME_FILE}")
    install(FILES "${POKROV_RUNTIME_DIR}/${POKROV_RUNTIME_FILE}"
      DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
      COMPONENT Runtime)
  endif()
endforeach()

if(EXISTS "${POKROV_RUNTIME_DIR}/slipstream-client.exe")
  if(NOT EXISTS "${POKROV_RUNTIME_DIR}/slipstream-LICENSE.txt")
    message(FATAL_ERROR "Missing bundled Slipstream license")
  endif()
  install(FILES "${POKROV_RUNTIME_DIR}/slipstream-client.exe"
    "${POKROV_RUNTIME_DIR}/slipstream-LICENSE.txt"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
endif()

if(EXISTS "${POKROV_RUNTIME_DIR}/pokrov-room.exe")
  install(FILES "${POKROV_RUNTIME_DIR}/pokrov-room.exe"
    "${POKROV_RUNTIME_DIR}/OpenFlux-LICENSE.txt"
    "${POKROV_RUNTIME_DIR}/SCTP-LICENSE.txt"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
endif()

if(EXISTS "${POKROV_RUNTIME_DIR}/pokrov-rtc.exe")
  install(FILES "${POKROV_RUNTIME_DIR}/pokrov-rtc.exe"
    "${POKROV_RUNTIME_DIR}/olcRTC-LICENSE.txt"
    "${POKROV_RUNTIME_DIR}/olcRTC-NOTICE.txt"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
endif()

# Approved local-DPI package assets are required. No fetching or execution;
# never package upstream .bat files.
foreach(POKROV_DPI_FILE winws2.exe cygwin1.dll WinDivert.dll WinDivert64.sys
    zapret-lib.lua zapret-antidpi.lua tls_clienthello_www_google_com.bin NOTICES.txt)
  if(NOT EXISTS "${POKROV_RUNTIME_DIR}/local-dpi/${POKROV_DPI_FILE}")
    message(FATAL_ERROR "Incomplete approved local-dpi bundle: ${POKROV_DPI_FILE}")
  endif()
  install(FILES "${POKROV_RUNTIME_DIR}/local-dpi/${POKROV_DPI_FILE}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/local-dpi" COMPONENT Runtime)
endforeach()

install(FILES "${POKROV_RUNTIME_DIR}/libcronet.NOTICES.txt"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

install(FILES
  "${CMAKE_CURRENT_SOURCE_DIR}/runner/resources/pokrov_tray.ico"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
