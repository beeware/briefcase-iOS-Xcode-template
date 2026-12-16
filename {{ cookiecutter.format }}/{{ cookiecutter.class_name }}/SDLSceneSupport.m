//
//  SDLSceneSupport.m
//  Adapt SDL2's UIKit backend to the UIScene life cycle.
//
//  Apps built with the iOS 27 SDK must adopt the UIScene life cycle; UIKit
//  refuses to launch an app that doesn't. SDL2 predates scenes: its app
//  delegate (SDLUIKitDelegate, installed by SDL_UIKitRunApp) creates windows
//  with -[UIWindow initWithFrame:], which aren't attached to any scene, and so
//  are never displayed.
//
//  This file:
//
//  * provides a scene delegate (PygameSceneDelegate), referenced from the
//    UIApplicationSceneManifest in Info.plist, so that the app uses the scene
//    life cycle. It records the app's window scene.
//
//  * makes -[UIWindow initWithFrame:] attach new windows to that scene, so the
//    windows SDL creates (the pygame window, and SDL's launch screen and
//    message box windows) are displayed.
//
//  Everything else is left to SDL: SDL's app delegate still runs the app (it
//  calls the Python app once launching has finished), and UIKit still posts
//  the UIApplication notifications that SDL uses to track the app's state.
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static UIWindowScene *pygame_window_scene = nil;

// Windows that were created before the scene connected, and so couldn't be
// attached to it. Held weakly, so windows that are released are dropped.
static NSHashTable<UIWindow *> *pygame_pending_windows = nil;

@interface PygameSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation PygameSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions
{
    if ([scene isKindOfClass:[UIWindowScene class]]) {
        pygame_window_scene = (UIWindowScene *)scene;

        // Attach any windows that were created before the scene connected.
        for (UIWindow *window in pygame_pending_windows.allObjects) {
            if (window.windowScene == nil) {
                window.windowScene = pygame_window_scene;
            }
        }
        [pygame_pending_windows removeAllObjects];
    }
}

- (void)sceneDidDisconnect:(UIScene *)scene
{
    if (scene == pygame_window_scene) {
        pygame_window_scene = nil;
    }
}

@end

@implementation UIWindow (PygameSceneSupport)

+ (void)load
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method original = class_getInstanceMethod(self, @selector(initWithFrame:));
        Method replacement = class_getInstanceMethod(self, @selector(pygame_initWithFrame:));
        method_exchangeImplementations(original, replacement);
    });
}

- (instancetype)pygame_initWithFrame:(CGRect)frame
{
    // After the method exchange, this calls the original initWithFrame:.
    UIWindow *window = [self pygame_initWithFrame:frame];
    if (window && window.windowScene == nil) {
        if (pygame_window_scene != nil) {
            window.windowScene = pygame_window_scene;
        } else {
            // The scene hasn't connected yet; attach the window when it does.
            if (pygame_pending_windows == nil) {
                pygame_pending_windows = [NSHashTable weakObjectsHashTable];
            }
            [pygame_pending_windows addObject:window];
        }
    }
    return window;
}

@end
