# ZZDDSCodeGen.cmake
#
# Provides zzdds_add_idl() — a CMake wrapper around the zidl IDL compiler that
# adds a build-time code-generation step and wires the generated sources into a
# target.
#
# Requires: ZZDDS::zzdds imported target (from find_package(ZZDDS CONFIG)) and
#           ZZDDS_ZIDL_EXECUTABLE, plus ZZDDS_ZIDL_PLUGIN_EXECUTABLE for WRAPPERS.
#
# Usage:
#
#   zzdds_add_idl(<target>
#       IDL_FILE   <path-to-idl>
#       [LANGUAGE  cpp|c]            # default: cpp
#       [WRAPPERS]                   # pass --plugin zzdds
#       [SPLIT_FILES]                # pass --split-files
#       [OUTPUT_DIR <dir>]           # default: ${CMAKE_CURRENT_BINARY_DIR}/zzdds-gen
#       [DEFINES  <D1> <D2> ...]     # preprocessor defines passed to zidl (-D)
#   )
#
#   The function:
#     - Runs zidl at build time to produce codecs and optional wrapper sources
#     - Adds generated sources to <target>
#     - Adds the output directory to <target>'s include path
#     - Links <target> against ZZDDS::zzdds
#

cmake_minimum_required(VERSION 3.16)

function(zzdds_add_idl target)
    cmake_parse_arguments(ARG
        "WRAPPERS;SPLIT_FILES"
        "IDL_FILE;LANGUAGE;OUTPUT_DIR"
        "DEFINES"
        ${ARGN}
    )

    if(NOT ARG_IDL_FILE)
        message(FATAL_ERROR "zzdds_add_idl: IDL_FILE is required")
    endif()

    if(NOT ARG_LANGUAGE)
        set(ARG_LANGUAGE "cpp")
    endif()

    if(NOT ARG_OUTPUT_DIR)
        set(ARG_OUTPUT_DIR "${CMAKE_CURRENT_BINARY_DIR}/zzdds-gen")
    endif()

    if(NOT ZZDDS_ZIDL_EXECUTABLE)
        message(FATAL_ERROR
            "zzdds_add_idl: ZZDDS_ZIDL_EXECUTABLE not set. "
            "Install zidl or set ZZDDS_ROOT to a full zzdds install.")
    endif()

    if(ARG_WRAPPERS AND NOT ZZDDS_ZIDL_PLUGIN_EXECUTABLE)
        message(FATAL_ERROR
            "zzdds_add_idl: ZZDDS_ZIDL_PLUGIN_EXECUTABLE not set. "
            "Install zidl-gen-zzdds or set ZZDDS_ROOT to a full zzdds install.")
    endif()

    get_filename_component(_idl_abs "${ARG_IDL_FILE}" ABSOLUTE
                           BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
    get_filename_component(_stem "${ARG_IDL_FILE}" NAME_WLE)

    # Build the zidl command line
    set(_deps "${_idl_abs}" "${ZZDDS_ZIDL_EXECUTABLE}")
    set(_zidl_args -b "${ARG_LANGUAGE}")
    if(ARG_WRAPPERS)
        list(APPEND _zidl_args --plugin zzdds --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}")
        list(APPEND _deps "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}")
    endif()
    if(ARG_SPLIT_FILES)
        list(APPEND _zidl_args --split-files)
    endif()
    foreach(_def IN LISTS ARG_DEFINES)
        list(APPEND _zidl_args -D "${_def}")
    endforeach()
    file(MAKE_DIRECTORY "${ARG_OUTPUT_DIR}")
    if(ARG_LANGUAGE STREQUAL "cpp")
        set(_header hpp)
        set(_source cpp)
    elseif(ARG_LANGUAGE STREQUAL "c")
        set(_header h)
        set(_source c)
    else()
        message(FATAL_ERROR "zzdds_add_idl: unsupported LANGUAGE '${ARG_LANGUAGE}' (expected 'cpp' or 'c')")
    endif()

    set(_base "${ARG_OUTPUT_DIR}/${_stem}")
    if(ARG_SPLIT_FILES OR ARG_WRAPPERS)
        # Split codecs depend on declaration names, and the plugin only
        # emits companions for IDLs with topics. Probe in a private directory
        # so stale or unrelated outputs cannot be linked.
        set(_probe "${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/${target}-${_stem}-idl")
        file(REMOVE_RECURSE "${_probe}")
        file(MAKE_DIRECTORY "${_probe}")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${_deps})
        execute_process(COMMAND "${ZZDDS_ZIDL_EXECUTABLE}" ${_zidl_args} -o "${_probe}" "${_idl_abs}"
                        RESULT_VARIABLE _rc
                        ERROR_VARIABLE _err)
        if(NOT _rc STREQUAL "0")
            file(REMOVE_RECURSE "${_probe}")
            message(FATAL_ERROR "Failed to determine generated outputs for ${_idl_abs}:\n${_err}")
        endif()
        file(GLOB _gen_outputs RELATIVE "${_probe}" "${_probe}/*.${_header}" "${_probe}/*.${_source}")
        file(REMOVE_RECURSE "${_probe}")
        if(NOT _gen_outputs)
            message(FATAL_ERROR "zzdds_add_idl: zidl produced no .${_header}/.${_source} files for ${_idl_abs}")
        endif()
        list(SORT _gen_outputs)
        list(TRANSFORM _gen_outputs PREPEND "${ARG_OUTPUT_DIR}/")
    else()
        set(_gen_outputs "${_base}.${_header}" "${_base}_cdr.${_source}")
    endif()
    list(APPEND _zidl_args -o "${ARG_OUTPUT_DIR}" "${_idl_abs}")

    add_custom_command(
        OUTPUT  ${_gen_outputs}
        COMMAND "${ZZDDS_ZIDL_EXECUTABLE}" ${_zidl_args}
        DEPENDS ${_deps}
        COMMENT "Generating ${ARG_LANGUAGE} bindings for ${ARG_IDL_FILE}"
        VERBATIM
    )

    target_sources("${target}" PRIVATE ${_gen_outputs})
    target_include_directories("${target}" PRIVATE "${ARG_OUTPUT_DIR}")
    target_link_libraries("${target}" PRIVATE ZZDDS::zzdds)
endfunction()
