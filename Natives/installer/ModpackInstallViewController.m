#import <CommonCrypto/CommonDigest.h>
#import "AFNetworking.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "ModpackInstallViewController.h"
#import "PLProfiles.h"
#import "UIKit+AFNetworking.h"
#import "UIKit+hook.h"
#import "WFWorkflowProgressView.h"
#import "modpack/ModrinthAPI.h"
#import "config.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#include <dlfcn.h>

#define kCurseForgeGameIDMinecraft 432
#define kCurseForgeClassIDModpack 4471
#define kCurseForgeClassIDMod 6

#define kSourceCurseForge 0
#define kSourceModrinth 1

@interface ModpackInstallViewController()<UIContextMenuInteractionDelegate>
@property(nonatomic) UISearchController *searchController;
@property(nonatomic) UIMenu *currentMenu;
@property(nonatomic) NSMutableArray *list;
@property(nonatomic) NSMutableDictionary *filters;
@property ModrinthAPI *modrinth;
@property(nonatomic) BOOL showingMods;
@property(nonatomic) BOOL useCurseForge;
@property(nonatomic) BOOL curseForgeLastPage;
// Set while installing
@property(nonatomic) NSString *mcVersion;
@property(nonatomic) NSString *loader;
@property(nonatomic) NSString *modsDir;
@property(nonatomic) NSMutableSet *done;
@property(nonatomic) NSString *failure;
@end

@implementation ModpackInstallViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = self.searchController;
    self.modrinth = [ModrinthAPI new];
    self.filters = @{
        @"isModpack": @(YES),
        @"name": @" "
        // mcVersion
    }.mutableCopy;
    [self updateButtons];
    [self updateSearchResults];
}

#pragma mark Buttons

- (void)updateButtons {
    NSMutableArray *items = [NSMutableArray new];
    [items addObject:[[UIBarButtonItem alloc] initWithTitle:self.showingMods ? @"Modpacks" : @"Mods"
        style:UIBarButtonItemStylePlain target:self action:@selector(actionToggleType)]];
    [items addObject:[[UIBarButtonItem alloc] initWithTitle:@"Boost FPS"
        style:UIBarButtonItemStylePlain target:self action:@selector(actionPerformance)]];
    if (self.showingMods) {
        [items addObject:[[UIBarButtonItem alloc] initWithTitle:self.useCurseForge ? @"Use Modrinth" : @"Use CurseForge"
            style:UIBarButtonItemStylePlain target:self action:@selector(actionToggleSource)]];
    }
    self.navigationItem.leftBarButtonItems = items;
}

- (void)reload {
    self.list = nil;
    [self.tableView reloadData];
    self.filters[@"name"] = @"\n"; // force a new search
    [self updateButtons];
    [self updateSearchResults];
}

- (void)actionToggleType {
    self.showingMods = !self.showingMods;
    if (!self.showingMods) self.useCurseForge = NO;
    self.filters[@"isModpack"] = @(!self.showingMods);
    [self reload];
}

- (void)actionToggleSource {
    if (!self.useCurseForge && !self.curseForgeKey) {
        showDialog(@"CurseForge key needed", @"Put your key in a file named curseforge_key.txt in the launcher's folder.");
        return;
    }
    self.useCurseForge = !self.useCurseForge;
    [self reload];
}

- (void)actionPerformance {
    [self installWithBlock:^BOOL{
        NSMutableArray *failed = [NSMutableArray new];
        for (NSString *slug in @[@"sodium", @"lithium", @"ferrite-core"]) {
            if (![self installProject:slug source:kSourceModrinth]) {
                [failed addObject:slug];
            }
        }
        if (failed.count > 0) {
            self.failure = [NSString stringWithFormat:@"Could not install: %@", [failed componentsJoinedByString:@", "]];
            return NO;
        }
        return YES;
    }];
}

#pragma mark Search

- (void)loadSearchResultsWithPrevList:(BOOL)prevList {
    NSString *name = self.searchController.searchBar.text;
    if (!prevList && [self.filters[@"name"] isEqualToString:name]) {
        return;
    }

    [self switchToLoadingState];
    BOOL curseForge = self.useCurseForge;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        self.filters[@"name"] = name;
        NSMutableArray *previous = prevList ? self.list : nil;
        if (curseForge) {
            self.list = [self searchCurseForge:name previous:previous];
        } else {
            self.list = [self.modrinth searchModWithFilters:self.filters previousPageResult:previous];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.list) {
                [self switchToReadyState];
                [self.tableView reloadData];
            } else {
                showDialog(localize(@"Error", nil), curseForge ? @"CurseForge search failed. Check your key." : self.modrinth.lastError.localizedDescription);
                [self actionClose];
            }
        });
    });
}

- (NSMutableArray *)searchCurseForge:(NSString *)name previous:(NSMutableArray *)previous {
    NSDictionary *response = [self curseForgeGet:@"mods/search" params:@{
        @"gameId": @(kCurseForgeGameIDMinecraft),
        @"classId": @(kCurseForgeClassIDMod),
        @"searchFilter": name ?: @"",
        @"sortField": @2,
        @"sortOrder": @"desc",
        @"pageSize": @50,
        @"index": @(previous.count)
    }];
    if (!response) return nil;
    NSMutableArray *result = previous ?: [NSMutableArray new];
    NSArray *data = response[@"data"];
    for (NSDictionary *hit in data) {
        NSDictionary *logo = [hit[@"logo"] isKindOfClass:NSDictionary.class] ? hit[@"logo"] : nil;
        [result addObject:@{
            @"apiSource": @(kSourceCurseForge),
            @"id": [hit[@"id"] stringValue],
            @"title": hit[@"name"],
            @"description": hit[@"summary"],
            @"imageUrl": logo[@"thumbnailUrl"] ?: @""
        }.mutableCopy];
    }
    self.curseForgeLastPage = data.count < 50;
    return result;
}

#pragma mark Single mod install

- (NSString *)curseForgeKey {
    NSString *path = [NSString stringWithFormat:@"%s/curseforge_key.txt", getenv("AME_HOME")];
    NSString *key = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    key = [key stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (key.length > 0) return key;
    const char *builtIn = CONFIG_CURSEFORGE_API_KEY;
    return builtIn ? @(builtIn) : nil;
}

- (NSData *)fetch:(NSURL *)url apiKey:(NSString *)apiKey {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (apiKey) [request setValue:apiKey forHTTPHeaderField:@"x-api-key"];
    __block NSData *result;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!error && ((NSHTTPURLResponse *)response).statusCode == 200) result = data;
        dispatch_semaphore_signal(semaphore);
    }] resume];
    dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    return result;
}

- (id)getJSON:(NSString *)base params:(NSDictionary *)params apiKey:(NSString *)apiKey {
    NSURLComponents *components = [NSURLComponents componentsWithString:base];
    NSMutableArray *query = [NSMutableArray new];
    for (NSString *key in params) {
        NSString *value = [NSString stringWithFormat:@"%@", params[key]];
        [query addObject:[NSURLQueryItem queryItemWithName:key value:value]];
    }
    if (query.count > 0) components.queryItems = query;
    NSData *data = [self fetch:components.URL apiKey:apiKey];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}

- (id)curseForgeGet:(NSString *)endpoint params:(NSDictionary *)params {
    NSString *url = [@"https://api.curseforge.com/v1/" stringByAppendingString:endpoint];
    return [self getJSON:url params:params apiKey:self.curseForgeKey];
}

- (BOOL)prepareProfile {
    NSString *versionId = PLProfiles.current.selectedProfile[@"lastVersionId"];
    NSString *lower = versionId.lowercaseString;
    if ([lower containsString:@"neoforge"]) self.loader = @"neoforge";
    else if ([lower containsString:@"forge"]) self.loader = @"forge";
    else if ([lower containsString:@"quilt"]) self.loader = @"quilt";
    else if ([lower containsString:@"fabric"]) self.loader = @"fabric";
    else {
        self.failure = @"Pick a Fabric, Forge, NeoForge or Quilt profile first.";
        return NO;
    }

    NSString *jsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), versionId];
    NSData *data = [NSData dataWithContentsOfFile:jsonPath];
    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    self.mcVersion = json[@"inheritsFrom"];
    if (!self.mcVersion) {
        self.failure = @"Launch this profile once, then try again.";
        return NO;
    }

    NSString *gameDir = [NSString stringWithFormat:@"%s/instances/%@/%@",
        getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
        [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]].stringByStandardizingPath;
    self.modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
    return [NSFileManager.defaultManager createDirectoryAtPath:self.modsDir
        withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)installWithBlock:(BOOL (^)(void))block {
    [self switchToLoadingState];
    self.failure = nil;
    self.done = [NSMutableSet new];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BOOL success = [self prepareProfile] && block();
        dispatch_async(dispatch_get_main_queue(), ^{
            [self switchToReadyState];
            if (success) {
                showDialog(@"Done", @"Mods installed.");
            } else {
                showDialog(localize(@"Error", nil), self.failure ?: @"No matching build, or the download failed.");
            }
        });
    });
}

- (BOOL)installProject:(NSString *)projectId source:(int)source {
    NSString *key = [NSString stringWithFormat:@"%d:%@", source, projectId];
    if ([self.done containsObject:key]) return YES;
    [self.done addObject:key];
    return source == kSourceCurseForge ? [self installCurseForge:projectId] : [self installModrinth:projectId version:nil];
}

- (BOOL)installModrinth:(NSString *)projectId version:(NSString *)versionId {
    NSDictionary *version;
    if (versionId) {
        version = [self getJSON:[@"https://api.modrinth.com/v2/version/" stringByAppendingString:versionId] params:nil apiKey:nil];
    } else {
        // Quilt can also load Fabric mods
        NSString *loaders = [self.loader isEqualToString:@"quilt"] ? @"[\"quilt\",\"fabric\"]" : [NSString stringWithFormat:@"[\"%@\"]", self.loader];
        NSString *url = [NSString stringWithFormat:@"https://api.modrinth.com/v2/project/%@/version", projectId];
        NSArray *versions = [self getJSON:url params:@{
            @"loaders": loaders,
            @"game_versions": [NSString stringWithFormat:@"[\"%@\"]", self.mcVersion]
        } apiKey:nil];
        version = versions.firstObject;
    }
    if (!version) return NO;

    NSDictionary *file = [version[@"files"] firstObject];
    for (NSDictionary *candidate in version[@"files"]) {
        if ([candidate[@"primary"] boolValue]) file = candidate;
    }
    if (![self download:file[@"url"] name:file[@"filename"] sha1:file[@"hashes"][@"sha1"] project:version[@"project_id"]]) {
        return NO;
    }

    for (NSDictionary *dependency in version[@"dependencies"]) {
        if (![dependency[@"dependency_type"] isEqual:@"required"]) continue;
        id depProject = dependency[@"project_id"];
        id depVersion = dependency[@"version_id"];
        if ([depProject isKindOfClass:NSString.class]) {
            if (![self installProject:depProject source:kSourceModrinth]) return NO;
        } else if ([depVersion isKindOfClass:NSString.class]) {
            if (![self installModrinth:nil version:depVersion]) return NO;
        }
    }
    return YES;
}

- (BOOL)installCurseForge:(NSString *)projectId {
    NSDictionary *loaderTypes = @{@"forge": @1, @"fabric": @4, @"quilt": @5, @"neoforge": @6};
    NSDictionary *response = [self curseForgeGet:[NSString stringWithFormat:@"mods/%@/files", projectId] params:@{
        @"gameVersion": self.mcVersion,
        @"modLoaderType": loaderTypes[self.loader],
        @"pageSize": @50
    }];
    NSDictionary *newest;
    for (NSDictionary *file in response[@"data"]) {
        if (!newest || [file[@"fileDate"] compare:newest[@"fileDate"]] == NSOrderedDescending) newest = file;
    }
    if (!newest) return NO;
    if (![newest[@"downloadUrl"] isKindOfClass:NSString.class]) {
        self.failure = @"The author of this mod blocks downloads outside CurseForge.";
        return NO;
    }
    NSString *sha1;
    for (NSDictionary *hash in newest[@"hashes"]) {
        if ([hash[@"algo"] intValue] == 1) sha1 = hash[@"value"];
    }
    if (![self download:newest[@"downloadUrl"] name:newest[@"fileName"] sha1:sha1 project:projectId]) {
        return NO;
    }
    for (NSDictionary *dependency in newest[@"dependencies"]) {
        // 3 means required
        if ([dependency[@"relationType"] intValue] == 3) {
            if (![self installProject:[dependency[@"modId"] stringValue] source:kSourceCurseForge]) return NO;
        }
    }
    return YES;
}

// Downloads a jar, checks it, and replaces any older copy of the same project
- (BOOL)download:(NSString *)urlString name:(NSString *)name sha1:(NSString *)sha1 project:(NSString *)project {
    NSURL *url = [NSURL URLWithString:urlString] ?: [NSURL URLWithString:
        [urlString stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLFragmentAllowedCharacterSet]];
    NSData *data = [self fetch:url apiKey:nil];
    if (!data) return NO;

    if (sha1) {
        unsigned char digest[CC_SHA1_DIGEST_LENGTH];
        CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
        NSMutableString *hex = [NSMutableString new];
        for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
        if ([hex caseInsensitiveCompare:sha1] != NSOrderedSame) return NO;
    }

    NSString *indexPath = [self.modsDir stringByAppendingPathComponent:@".conquer-mods.json"];
    NSData *indexData = [NSData dataWithContentsOfFile:indexPath];
    NSMutableDictionary *index = indexData ? [NSJSONSerialization JSONObjectWithData:indexData
        options:NSJSONReadingMutableContainers error:nil] : nil;
    if (!index) index = [NSMutableDictionary new];

    NSString *fileName = name.lastPathComponent;
    NSString *oldName = index[project];
    if (![data writeToFile:[self.modsDir stringByAppendingPathComponent:fileName] atomically:YES]) return NO;
    if (oldName && ![oldName isEqualToString:fileName]) {
        [NSFileManager.defaultManager removeItemAtPath:[self.modsDir stringByAppendingPathComponent:oldName] error:nil];
    }
    index[project] = fileName;
    [[NSJSONSerialization dataWithJSONObject:index options:0 error:nil] writeToFile:indexPath atomically:YES];
    return YES;
}

#pragma mark Screen state

- (void)updateSearchResults {
    [self loadSearchResultsWithPrevList:NO];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(updateSearchResults) object:nil];
    [self performSelector:@selector(updateSearchResults) withObject:nil afterDelay:0.5];
}

- (void)actionClose {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (void)switchToLoadingState {
    UIActivityIndicatorView *indicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:indicator];
    [indicator startAnimating];
    self.navigationController.modalInPresentation = YES;
    self.tableView.allowsSelection = NO;
    for (UIBarButtonItem *item in self.navigationItem.leftBarButtonItems) item.enabled = NO;
}

- (void)switchToReadyState {
    UIActivityIndicatorView *indicator = (id)self.navigationItem.rightBarButtonItem.customView;
    [indicator stopAnimating];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(actionClose)];
    self.navigationController.modalInPresentation = NO;
    self.tableView.allowsSelection = YES;
    for (UIBarButtonItem *item in self.navigationItem.leftBarButtonItems) item.enabled = YES;
}

#pragma mark UIContextMenu

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location
{
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu * _Nullable(NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return self.currentMenu;
    }];
}

- (_UIContextMenuStyle *)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
{
    _UIContextMenuStyle *style = [_UIContextMenuStyle defaultStyle];
    style.preferredLayout = 3; // _UIContextMenuLayoutCompactMenu
    return style;
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.list.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.imageView.contentMode = UIViewContentModeScaleToFill;
        cell.imageView.clipsToBounds = YES;
    }

    NSDictionary *item = self.list[indexPath.row];
    cell.textLabel.text = item[@"title"];
    cell.detailTextLabel.text = item[@"description"];
    UIImage *fallbackImage = [UIImage imageNamed:@"DefaultProfile"];
    NSString *imageUrl = [item[@"imageUrl"] isKindOfClass:NSString.class] ? item[@"imageUrl"] : @"";
    [cell.imageView setImageWithURL:[NSURL URLWithString:imageUrl] placeholderImage:fallbackImage];

    BOOL lastPage = self.useCurseForge ? self.curseForgeLastPage : self.modrinth.reachedLastPage;
    if (!lastPage && indexPath.row == self.list.count-1) {
        [self loadSearchResultsWithPrevList:YES];
    }

    return cell;
}

- (void)showDetails:(NSDictionary *)details atIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];

    NSMutableArray<UIAction *> *menuItems = [[NSMutableArray alloc] init];
    [details[@"versionNames"] enumerateObjectsUsingBlock:
    ^(NSString *name, NSUInteger i, BOOL *stop) {
        NSString *nameWithVersion = name;
        NSString *mcVersion = details[@"mcVersionNames"][i];
        if (![name hasSuffix:mcVersion]) {
            nameWithVersion = [NSString stringWithFormat:@"%@ - %@", name, mcVersion];
        }
        [menuItems addObject:[UIAction
            actionWithTitle:nameWithVersion
            image:nil identifier:nil
            handler:^(UIAction *action) {
            [self actionClose];
            NSString *tmpIconPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
                [UIImagePNGRepresentation([cell.imageView.image _imageWithSize:CGSizeMake(40, 40)]) writeToFile:tmpIconPath atomically:YES];
            [self.modrinth installModpackFromDetail:self.list[indexPath.row] atIndex:i];
        }]];
    }];

    self.currentMenu = [UIMenu menuWithTitle:@"" children:menuItems];
    UIContextMenuInteraction *interaction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    cell.detailTextLabel.interactions = @[interaction];
    [interaction _presentMenuAtLocation:CGPointZero];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.list[indexPath.row];
    if (self.showingMods) {
        [tableView deselectRowAtIndexPath:indexPath animated:NO];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:item[@"title"]
            message:@"Install into the selected profile?" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self installWithBlock:^BOOL{
                return [self installProject:item[@"id"] source:[item[@"apiSource"] intValue]];
            }];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if ([item[@"versionDetailsLoaded"] boolValue]) {
        [self showDetails:item atIndexPath:indexPath];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    [self switchToLoadingState];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self.modrinth loadDetailsOfMod:self.list[indexPath.row]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self switchToReadyState];
            if ([item[@"versionDetailsLoaded"] boolValue]) {
                [self showDetails:item atIndexPath:indexPath];
            } else {
                showDialog(localize(@"Error", nil), self.modrinth.lastError.localizedDescription);
            }
        });
    });
}

@end
