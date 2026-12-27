#import <objc/runtime.h>

#import "SceneDelegate.h"
#import "SurfaceViewController.h"
#import "customcontrols/ControlButton.h"
#import "PLProfiles.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#include "glfw_keycodes.h"

extern UIWindow *mainWindow;

// Conquer touch control tweaks, layered over the launcher's visibility logic
@implementation SurfaceViewController (Conquer)

+ (void)load {
    Method original = class_getInstanceMethod(self, NSSelectorFromString(@"updateControlHiddenState:"));
    Method replacement = class_getInstanceMethod(self, @selector(conquer_updateControlHiddenState:));
    if (original && replacement) {
        method_exchangeImplementations(original, replacement);
    }
}

- (void)conquer_updateControlHiddenState:(BOOL)hide {
    // Keep controls hidden after menus open or close, until Hide GUI is tapped again
    BOOL toggled = [[self valueForKey:@"toggleHidden"] boolValue];
    // Implementations are exchanged, so this calls the original
    [self conquer_updateControlHiddenState:hide || toggled];

    BOOL isDefault = [[PLProfiles resolveKeyForCurrentProfile:@"defaultTouchCtrl"] isEqual:@"default.json"];
    UIView *layout = [self valueForKey:@"ctrlView"];
    for (UIView *view in layout.subviews) {
        if (![view isKindOfClass:ControlButton.class]) continue;
        ControlButton *button = (ControlButton *)view;
        NSArray *keycodes = button.properties[@"keycodes"];
        if ([keycodes containsObject:@(SPECIALBTN_TOGGLECTRL)]) {
            button.alpha = toggled ? 0.2 : 0.6;
        } else {
            button.alpha = 0.6;
            if (isDefault && [keycodes containsObject:@(SPECIALBTN_MOUSEMID)]) {
                button.hidden = YES;
            }
        }
    }
}

@end

@interface SceneDelegate ()

@end

@implementation SceneDelegate


- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.frame = windowScene.coordinateSpace.bounds;
    mainWindow = self.window;
    self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.window.backgroundColor = UIColor.blackColor;
    self.window.tintColor = [UIColor colorWithWhite:0.8 alpha:1.0];
    launchInitialViewController(self.window);
    [self.window makeKeyAndVisible];
}


- (void)sceneDidDisconnect:(UIScene *)scene {
    // Called as the scene is being released by the system.
}


- (void)sceneDidBecomeActive:(UIScene *)scene {
    // Called when the scene has moved from an inactive state to an active state.
}


- (void)sceneWillResignActive:(UIScene *)scene {
    // Called when the scene will move from an active state to an inactive state.
}


- (void)sceneWillEnterForeground:(UIScene *)scene {
    // Called as the scene transitions from the background to the foreground.
}


- (void)sceneDidEnterBackground:(UIScene *)scene {
    CallbackBridge_pauseGameIfNeed();
}

@end
