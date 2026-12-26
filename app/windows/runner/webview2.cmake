# Set DSH_WEBVIEW2_NUPKG to the downloaded package for offline builds.
set(wv_name "microsoft.web.webview2.1.0.2903.40")
set(wv_hash "ef128016dd1e51c59178c827ed5b8aa3322c57afa8675d930f8109505542ad74")
set(wv_root "${CMAKE_CURRENT_BINARY_DIR}/${wv_name}")
set(wv_package "$ENV{DSH_WEBVIEW2_NUPKG}")
if(NOT wv_package)
  set(wv_package "${wv_root}.nupkg")
  file(DOWNLOAD
    "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.2903.40/${wv_name}.nupkg"
    "${wv_package}" TLS_VERIFY ON EXPECTED_HASH "SHA256=${wv_hash}")
else()
  file(SHA256 "${wv_package}" wv_actual)
  if(NOT wv_actual STREQUAL wv_hash)
    message(FATAL_ERROR "DSH_WEBVIEW2_NUPKG must be the original ${wv_name}.nupkg")
  endif()
endif()

set(wv_native "${wv_root}/build/native")
set(wv_loader "${wv_native}/x64/WebView2LoaderStatic.lib")
if(NOT EXISTS "${wv_loader}" OR NOT EXISTS "${wv_native}/include/WebView2.h")
  file(MAKE_DIRECTORY "${wv_root}")
  execute_process(COMMAND "${CMAKE_COMMAND}" -E tar xf "${wv_package}"
    WORKING_DIRECTORY "${wv_root}" RESULT_VARIABLE wv_error)
  if(NOT wv_error EQUAL 0)
    message(FATAL_ERROR "Cannot extract ${wv_name}")
  endif()
endif()
target_include_directories(${BINARY_NAME} SYSTEM PRIVATE "${wv_native}/include")
target_link_libraries(${BINARY_NAME} PRIVATE "${wv_loader}" "version.lib" "shlwapi.lib")
