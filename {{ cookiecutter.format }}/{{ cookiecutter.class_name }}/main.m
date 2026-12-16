//
//  main.m
//  A main module for starting Python projects under iOS.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <Python/Python.h>
#include <dlfcn.h>


void crash_dialog(NSString *);
NSString * format_traceback(PyObject *type, PyObject *value, PyObject *traceback);
int run_app_module(int argc, char *argv[]);

// SDL owns the UIApplication of an SDL app. SDL is statically linked into
// pygame's extension module (pygame.base), so its entry point is looked up
// at runtime, once that module has been imported.
typedef int (*SDL_main_func)(int argc, char *argv[]);
typedef int (*SDL_UIKitRunApp_func)(int argc, char *argv[], SDL_main_func main);

static const char *app_module_str;

int main(int argc, char *argv[]) {
    int ret = 0;
    PyStatus status;
    PyPreConfig preconfig;
    PyConfig config;
    NSString *python_tag;
    NSString *python_home;
    NSString *app_module_name;
    NSString *path;
    wchar_t *wtmp_str;
    wchar_t *app_packages_path_str;
    PyObject *app_packages_path;
    PyObject *module;
    PyObject *module_attr;
    PyObject *method_args;
    PyObject *result;
    PyObject *exc_type;
    PyObject *exc_value;
    PyObject *exc_traceback;
    const char *console_output_env;
    BOOL console_output;

    @autoreleasepool {
        // iOS doesn't export an LANG environment variable; that variable is
        // needed to set the locale correctly on startup.
        setenv("LANG", [[NSString stringWithFormat:@"%@.UTF-8", NSLocale.currentLocale.localeIdentifier] UTF8String], 1);

        NSString *resourcePath = [[NSBundle mainBundle] resourcePath];

        // By default, Python's stdout and stderr are written to the Apple
        // system log. If BRIEFCASE_CONSOLE_OUTPUT=1 is set in the environment
        // (e.g., by Briefcase when it launches the app on a physical device
        // and streams the process console), write them to the process's
        // real stdout and stderr instead.
        console_output_env = getenv("BRIEFCASE_CONSOLE_OUTPUT");
        console_output = console_output_env != NULL && strcmp(console_output_env, "1") == 0;
        if (console_output) {
            NSLog(@"Python stdout and stderr will be written to the console.");
        }

        // Generate an isolated Python configuration.
        NSLog(@"Configuring isolated Python...");
        PyPreConfig_InitIsolatedConfig(&preconfig);
        PyConfig_InitIsolatedConfig(&config);

        // Configure the Python interpreter:
        // Enforce UTF-8 encoding for stderr, stdout, file-system encoding and locale.
        // See https://docs.python.org/3/library/os.html#python-utf-8-mode.
        preconfig.utf8_mode = 1;
        // Ensure the locale is set (isolated interpreters won't by default)
        preconfig.configure_locale = 1;
        // Don't buffer stdio. We want output to appears in the log immediately
        config.buffered_stdio = 0;
        // Don't write bytecode; we can't modify the app bundle
        // after it has been signed.
        config.write_bytecode = 0;
        // Ensure that signal handlers are installed
        config.install_signal_handlers = 1;
        // Isolated apps need to set the full PYTHONPATH manually.
        config.module_search_paths_set = 1;
        {% if cookiecutter.python_version|minor_version >= 14 -%}
        // Enable the use of the system logger, unless console output has
        // been requested.
        config.use_system_logger = !console_output;
        {% endif -%}
        // For debugging - enable verbose mode.
        // config.verbose = 1;

        NSLog(@"Pre-initializing Python runtime...");
        status = Py_PreInitialize(&preconfig);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to pre-initialize Python interpreter: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }

        // Set the home for the Python interpreter
        python_tag = @"{{ cookiecutter.python_version|py_tag }}";
        python_home = [NSString stringWithFormat:@"%@/python", resourcePath, nil];
        NSLog(@"PythonHome: %@", python_home);
        wtmp_str = Py_DecodeLocale([python_home UTF8String], NULL);
        status = PyConfig_SetString(&config, &config.home, wtmp_str);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to set PYTHONHOME: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }
        PyMem_RawFree(wtmp_str);

        // Determine the app module name
        app_module_name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"MainModule"];
        if (app_module_name == NULL) {
            NSLog(@"Unable to identify app module name.");
        }
        app_module_str = [app_module_name UTF8String];
        status = PyConfig_SetBytesString(&config, &config.run_module, app_module_str);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to set app module name: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }

        // Read the site config
        status = PyConfig_Read(&config);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to read site config: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }

        // Set the full module path. This includes the stdlib, site-packages, and app code.
        NSLog(@"PYTHONPATH:");
        // The unpacked form of the stdlib
        path = [NSString stringWithFormat:@"%@/lib/python%@", python_home, python_tag, nil];
        NSLog(@"- %@", path);
        wtmp_str = Py_DecodeLocale([path UTF8String], NULL);
        status = PyWideStringList_Append(&config.module_search_paths, wtmp_str);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to set unpacked form of stdlib path: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }
        PyMem_RawFree(wtmp_str);

        // The binary modules in the stdlib
        path = [NSString stringWithFormat:@"%@/lib/python%@/lib-dynload", python_home, python_tag, nil];
        NSLog(@"- %@", path);
        wtmp_str = Py_DecodeLocale([path UTF8String], NULL);
        status = PyWideStringList_Append(&config.module_search_paths, wtmp_str);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to set unpacked form of stdlib path: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }
        PyMem_RawFree(wtmp_str);

        // Add the app path
        path = [NSString stringWithFormat:@"%@/app", resourcePath, nil];
        NSLog(@"- %@", path);
        wtmp_str = Py_DecodeLocale([path UTF8String], NULL);
        status = PyWideStringList_Append(&config.module_search_paths, wtmp_str);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to set app path: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }
        PyMem_RawFree(wtmp_str);

        NSLog(@"Configure argc/argv...");
        status = PyConfig_SetBytesArgv(&config, argc, argv);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to configure argc/argv: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }

        NSLog(@"Initializing Python runtime...");
        status = Py_InitializeFromConfig(&config);
        if (PyStatus_Exception(status)) {
            crash_dialog([NSString stringWithFormat:@"Unable to initialize Python interpreter: %s", status.err_msg, nil]);
            PyConfig_Clear(&config);
            Py_ExitStatusException(status);
        }

        @try {
            // Adding the app_packages as site directory.
            //
            // This adds app_packages to sys.path and executes any .pth
            // files in that directory.
            path = [NSString stringWithFormat:@"%@/app_packages", resourcePath, nil];
            app_packages_path_str = Py_DecodeLocale([path UTF8String], NULL);

            NSLog(@"Adding app_packages as site directory: %@", path);

            module = PyImport_ImportModule("site");
            if (module == NULL) {
                crash_dialog(@"Could not import site module");
                exit(-11);
            }

            module_attr = PyObject_GetAttrString(module, "addsitedir");
            if (module_attr == NULL || !PyCallable_Check(module_attr)) {
                crash_dialog(@"Could not access site.addsitedir");
                exit(-12);
            }

            app_packages_path = PyUnicode_FromWideChar(app_packages_path_str, wcslen(app_packages_path_str));
            if (app_packages_path == NULL) {
                crash_dialog(@"Could not convert app_packages path to unicode");
                exit(-13);
            }
            PyMem_RawFree(app_packages_path_str);

            method_args = Py_BuildValue("(O)", app_packages_path);
            if (method_args == NULL) {
                crash_dialog(@"Could not create arguments for site.addsitedir");
                exit(-14);
            }

            result = PyObject_CallObject(module_attr, method_args);
            if (result == NULL) {
                crash_dialog(@"Could not add app_packages directory using site.addsitedir");
                exit(-15);
            }

            // Import pygame, and hand control of the app to SDL. SDL creates the
            // UIApplication (with its own app delegate), and once the app has
            // finished launching, calls run_app_module() to run the Python app
            // on the main thread, the same way SDL would call SDL_main().
            NSLog(@"Importing pygame...");
            module = PyImport_ImportModule("pygame.base");
            if (module == NULL) {
                PyErr_Fetch(&exc_type, &exc_value, &exc_traceback);
                PyErr_NormalizeException(&exc_type, &exc_value, &exc_traceback);
                crash_dialog(format_traceback(exc_type, exc_value, exc_traceback));
                exit(-16);
            }

            // pygame.base is loaded with RTLD_LOCAL, so its symbols aren't
            // globally visible; look the symbol up in that image. The app
            // build moves extension modules into frameworks; once loaded, the
            // module's __spec__.origin is the framework binary (a .fwork
            // origin is handled in case it isn't). dlopen() of an
            // already-loaded image returns a handle to it.
            void *pygame_base = NULL;
            module_attr = PyObject_GetAttrString(module, "__spec__");
            module_attr = module_attr ? PyObject_GetAttrString(module_attr, "origin") : NULL;
            NSString *origin = module_attr ? [NSString stringWithUTF8String:PyUnicode_AsUTF8(module_attr)] : nil;
            if ([origin hasSuffix:@".fwork"]) {
                // A .fwork file contains the path of the framework binary,
                // relative to the app bundle.
                NSString *framework_path = [NSString stringWithContentsOfFile:origin encoding:NSUTF8StringEncoding error:nil];
                origin = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:
                    [framework_path stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
            }
            if (origin) {
                pygame_base = dlopen([origin UTF8String], RTLD_NOW | RTLD_NOLOAD);
            }
            SDL_UIKitRunApp_func SDL_UIKitRunApp = pygame_base ? (SDL_UIKitRunApp_func)dlsym(pygame_base, "SDL_UIKitRunApp") : NULL;
            if (SDL_UIKitRunApp == NULL) {
                crash_dialog([NSString stringWithFormat:@"Could not find SDL_UIKitRunApp in %@: %s", origin, dlerror(), nil]);
                exit(-17);
            }

            // SDL calls run_app_module() with the GIL held by this thread;
            // the interpreter was initialized on this (main) thread.
            ret = SDL_UIKitRunApp(argc, argv, run_app_module);
        }
        @catch (NSException *exception) {
            crash_dialog([NSString stringWithFormat:@"Python runtime error: %@", [exception reason]]);
            ret = -7;
        }
        @finally {
            // Force a full GC pass while the interpreter is alive and a pool is
            // in place, so Python drops any ObjC references and anything
            // autoreleased lands in this pool.
            PyGC_Collect();
        }
    }
    // Autorelease pool is drained; any Python -dealloc has run against a live interpreter.
    Py_Finalize();

    exit(ret);
    return ret;
}

/**
 * Run the app's main module. This is called by SDL on the main thread, once
 * the UIApplication has finished launching (SDL's equivalent of SDL_main).
 * It returns when the app module returns; SDL then lets the app continue to
 * run its event loop.
 */
int run_app_module(int argc, char *argv[]) {
    int ret = 0;
    NSString *app_module_name = [NSString stringWithUTF8String:app_module_str];
    NSString *traceback_str;
    PyObject *app_module;
    PyObject *module;
    PyObject *module_attr;
    PyObject *method_args;
    PyObject *result;
    PyObject *exc_type;
    PyObject *exc_value;
    PyObject *exc_traceback;
    PyObject *systemExit_code;

    // Start the app module.
    //
    // From here to Py_ObjectCall(runmodule...) is effectively
    // a copy of Py_RunMain() (and, more specifically, the
    // pymain_run_module() method); we need to re-implement it
    // because we need to be able to inspect the error state of
    // the interpreter, not just the return code of the module.
    NSLog(@"Running app module: %@", app_module_name);
    module = PyImport_ImportModule("runpy");
    if (module == NULL) {
        crash_dialog(@"Could not import runpy module");
        exit(-2);
    }

    module_attr = PyObject_GetAttrString(module, "_run_module_as_main");
    if (module_attr == NULL) {
        crash_dialog(@"Could not access runpy._run_module_as_main");
        exit(-3);
    }

    app_module = PyUnicode_FromString(app_module_str);
    if (app_module == NULL) {
        crash_dialog(@"Could not convert module name to unicode");
        exit(-3);
    }

    method_args = Py_BuildValue("(Oi)", app_module, 0);
    if (method_args == NULL) {
        crash_dialog(@"Could not create arguments for runpy._run_module_as_main");
        exit(-4);
    }

    // Print a separator to differentiate Python startup logs from app logs
    NSLog(@"---------------------------------------------------------------------------");

    // Invoke the app module
    result = PyObject_Call(module_attr, method_args, NULL);

    if (result == NULL) {
        // Retrieve the current error state of the interpreter.
        PyErr_Fetch(&exc_type, &exc_value, &exc_traceback);
        PyErr_NormalizeException(&exc_type, &exc_value, &exc_traceback);

        if (exc_traceback == NULL) {
            crash_dialog(@"Could not retrieve traceback");
            exit(-5);
        }

        traceback_str = NULL;
        if (PyErr_GivenExceptionMatches(exc_value, PyExc_SystemExit)) {
            systemExit_code = PyObject_GetAttrString(exc_value, "code");
            if (systemExit_code == NULL) {
                traceback_str = @"Could not determine exit code";
                ret = -10;
            } else if (systemExit_code == Py_None) {
                // SystemExit with a code of None; documented as a
                // return code of 0.
                ret = 0;
            } else if (PyLong_Check(systemExit_code)) {
                // SystemExit with error code
                ret = (int) PyLong_AsLong(systemExit_code);
            } else {
                // Any other SystemExit value - convert to a string, and
                // use the string as the traceback, and use the
                // documented SystemExit return value of 1.
                ret = 1;
                traceback_str = [NSString stringWithUTF8String:PyUnicode_AsUTF8(PyObject_Str(systemExit_code))];
            }
        } else {
            // Non-SystemExit; likely an uncaught exception
            NSLog(@"---------------------------------------------------------------------------\n");
            NSLog(@"Application quit abnormally (Exit code %d)!", ret);
            ret = -6;
            traceback_str = format_traceback(exc_type, exc_value, exc_traceback);
        }

        if (traceback_str != NULL) {
            // Display stack trace in the crash dialog.
            crash_dialog(traceback_str);
        }
    }

    // A pygame app returns from its main module when it quits; exit the
    // process (as a desktop pygame app would), rather than leaving an empty
    // app running.
    PyGC_Collect();
    Py_Finalize();
    exit(ret);
    return ret;
}

/**
 * Construct and display a modal dialog to the user that contains
 * details of an error during application execution (usually a traceback).
 */
void crash_dialog(NSString *details) {
    NSLog(@"Application has crashed!");
    NSLog(@"========================");

    NSArray *lines = [details componentsSeparatedByString:@"\n"];
    for (NSString *line in lines) {
        NSLog(@"%@", line);
    }

    // TODO - acutally make this a dialog
    // NSString *full_message = [NSString stringWithFormat:@"An unexpected error occurred.\n%@", details];
    // // Create a stack trace dialog
    // [UIAlertController alertControllerWithTitle:@"Application has crashed"
    //                                     message:full_message
    //                              preferredStyle:UIAlertControllerStyleAlert];
}

/**
 * Convert a Python traceback object into a user-suitable string, stripping off
 * stack context that comes from this stub binary.
 *
 * If any error occurs processing the traceback, the error message returned
 * will describe the mode of failure.
 */
NSString *format_traceback(PyObject *type, PyObject *value, PyObject *traceback) {
    NSRegularExpression *regex;
    NSString *traceback_str;
    PyObject *traceback_list;
    PyObject *traceback_module;
    PyObject *format_exception;
    PyObject *traceback_unicode;
    PyObject *inner_traceback;

    // Drop the top two stack frames; these are internal
    // wrapper logic, and not in the control of the user.
    for (int i = 0; i < 2; i++) {
        inner_traceback = PyObject_GetAttrString(traceback, "tb_next");
        if (inner_traceback != NULL) {
            traceback = inner_traceback;
        }
    }

    // Format the traceback.
    traceback_module = PyImport_ImportModule("traceback");
    if (traceback_module == NULL) {
        NSLog(@"Could not import traceback");
        return @"Could not import traceback";
    }

    format_exception = PyObject_GetAttrString(traceback_module, "format_exception");
    if (format_exception && PyCallable_Check(format_exception)) {
        traceback_list = PyObject_CallFunctionObjArgs(format_exception, type, value, traceback, NULL);
    } else {
        NSLog(@"Could not find 'format_exception' in 'traceback' module");
        return @"Could not find 'format_exception' in 'traceback' module";
    }
    if (traceback_list == NULL) {
        NSLog(@"Could not format traceback");
        return @"Could not format traceback";
    }

    traceback_unicode = PyUnicode_Join(PyUnicode_FromString(""), traceback_list);
    traceback_str = [NSString stringWithUTF8String:PyUnicode_AsUTF8(PyObject_Str(traceback_unicode))];

    // Take the opportunity to clean up the source path,
    // so paths only refer to the "app local" path.
    regex = [NSRegularExpression regularExpressionWithPattern:@"^  File \"/.*/(.*?).app/Library"
                                                      options:NSRegularExpressionAnchorsMatchLines
                                                        error:nil];
    traceback_str = [regex stringByReplacingMatchesInString:traceback_str
                                                    options:0
                                                      range:NSMakeRange(0, [traceback_str length])
                                               withTemplate:@"  File \"$1.app/Library"];

    return traceback_str;
}
