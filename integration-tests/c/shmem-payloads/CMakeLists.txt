cmake_minimum_required(VERSION 3.14)
project(zzdds_integration_shmem_payloads_c C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

if(MSVC)
    # MSVC gates <stdatomic.h> behind this flag (error C1189 "C atomic support
    # is not enabled"); it needs /std:c11, which CMAKE_C_STANDARD 11 sets.
    add_compile_options(/experimental:c11atomics)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    add_link_options(/STACK:8388608)
endif()

find_package(ZZDDS REQUIRED)

if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(FRAME_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/payload_frame.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/payload_frame.h" "${GENERATED_DIR}/payload_frame_cdr.c"
    "${GENERATED_DIR}/payload_frame_zzdds.h" "${GENERATED_DIR}/payload_frame_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${FRAME_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${FRAME_IDL}"
    COMMENT "Generating PayloadFrame TypeSupport from payload_frame.idl"
    VERBATIM
)
add_custom_target(generate_shmem_payloads_types DEPENDS ${TOPIC_FILES})

add_library(shmem_payloads_types STATIC "${GENERATED_DIR}/payload_frame_cdr.c" "${GENERATED_DIR}/payload_frame_zzdds.c")
add_dependencies(shmem_payloads_types generate_shmem_payloads_types)
target_include_directories(shmem_payloads_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(shmem_payloads_types PUBLIC ZZDDS::zzdds)

add_executable(shmem_payloads_publisher src/publisher.c)
target_link_libraries(shmem_payloads_publisher PRIVATE shmem_payloads_types ZZDDS::zzdds)

add_executable(shmem_payloads_subscriber src/subscriber.c)
target_link_libraries(shmem_payloads_subscriber PRIVATE shmem_payloads_types ZZDDS::zzdds)
