#import <CommonCrypto/CommonDigest.h>

#import "ModBrowserViewController.h"
#import "PLProfiles.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

@interface ModBrowserViewController()
@property(nonatomic) NSArray *results;
@property(nonatomic) NSString *gameVersion;
@property(nonatomic) NSString *modsDir;
@property(nonatomic) BOOL busy;
@end

@implementation ModBrowserViewController

- (instancetype)init {
    self = [super init];
    self.title = @"Mods";
    return self;
}

- (NSString *)imageName {
    return @"puzzlepiece";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 56)];
    bar.placeholder = @"Search Modrinth";
    bar.delegate = self;
    self.tableView.tableHeaderView = bar;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    NSDictionary *profile = PLProfiles.current.selectedProfile;
    NSString *versionId = profile[@"lastVersionId"];
    NSString *version = nil;
    NSString *prefix = @"fabric-loader-";
    if ([versionId hasPrefix:prefix]) {
        NSString *rest = [versionId substringFromIndex:prefix.length];
        NSRange dash = [rest rangeOfString:@"-"];
        if (dash.location != NSNotFound) {
            version = [rest substringFromIndex:dash.location + 1];
        }
    }
    NSString *gameDir = [PLProfiles resolveKeyForCurrentProfile:@"gameDir"];
    NSString *base = [@(getenv("GAME_DIR")) stringByAppendingPathComponent:gameDir];
    self.modsDir = [base stringByAppendingPathComponent:@"mods"];
    if (!version) {
        self.gameVersion = nil;
        self.results = @[];
        [self.tableView reloadData];
        showDialog(@"Mods", @"Select a Fabric profile first, then open Mods again.");
    } else if (![version isEqualToString:self.gameVersion]) {
        self.gameVersion = version;
        [self search:@""];
    }
}

// Blocking request, call only off the main thread
- (NSData *)fetch:(NSURL *)url {
    if (![url.scheme isEqualToString:@"https"]) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:@"inqibrahim-creator/Conquer-IOS" forHTTPHeaderField:@"User-Agent"];
    __block NSData *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!error && ((NSHTTPURLResponse *)response).statusCode == 200) {
            result = data;
        }
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return result;
}

- (id)api:(NSString *)path query:(NSDictionary *)query {
    NSURLComponents *url = [NSURLComponents componentsWithString:[@"https://api.modrinth.com/v2/" stringByAppendingString:path]];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *key in query) {
        [items addObject:[NSURLQueryItem queryItemWithName:key value:query[key]]];
    }
    if (items.count > 0) url.queryItems = items;
    NSData *data = [self fetch:url.URL];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}

- (void)search:(NSString *)text {
    if (!self.gameVersion) return;
    NSString *facets = [NSString stringWithFormat:@"[[\"project_type:mod\"],[\"categories:fabric\"],[\"versions:%@\"]]", self.gameVersion];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *json = [self api:@"search" query:@{@"query": text, @"facets": facets, @"limit": @"30"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!json) {
                showDialog(@"Mods", @"Could not reach Modrinth.");
                return;
            }
            self.results = json[@"hits"];
            [self.tableView reloadData];
        });
    });
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    [self search:searchBar.text];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.results.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mod"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"mod"];
    }
    cell.textLabel.text = self.results[indexPath.row][@"title"];
    cell.detailTextLabel.text = self.results[indexPath.row][@"description"];
    return cell;
}

// Downloads one version and its required dependencies. Returns an error message or nil.
- (NSString *)install:(NSDictionary *)version visited:(NSMutableSet *)visited {
    NSString *projectId = version[@"project_id"];
    if ([visited containsObject:projectId]) return nil;
    [visited addObject:projectId];

    for (NSDictionary *dep in version[@"dependencies"]) {
        if (![dep[@"dependency_type"] isEqual:@"required"]) continue;
        NSDictionary *depVersion = nil;
        if ([dep[@"version_id"] isKindOfClass:NSString.class]) {
            depVersion = [self api:[@"version/" stringByAppendingString:dep[@"version_id"]] query:nil];
        } else if ([dep[@"project_id"] isKindOfClass:NSString.class]) {
            depVersion = [self latestVersion:dep[@"project_id"]];
        }
        if (!depVersion) return @"A required dependency could not be found.";
        NSString *error = [self install:depVersion visited:visited];
        if (error) return error;
    }

    NSDictionary *file = [version[@"files"] firstObject];
    for (NSDictionary *candidate in version[@"files"]) {
        if ([candidate[@"primary"] boolValue]) file = candidate;
    }
    if (!file) return @"This mod has no downloadable file.";
    NSString *path = [self.modsDir stringByAppendingPathComponent:[file[@"filename"] lastPathComponent]];
    if ([NSFileManager.defaultManager fileExistsAtPath:path]) return nil;

    NSData *data = [self fetch:[NSURL URLWithString:file[@"url"]]];
    if (!data) return @"Download failed.";
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *sha1 = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        [sha1 appendFormat:@"%02x", digest[i]];
    }
    if (![sha1 isEqualToString:file[@"hashes"][@"sha1"]]) return @"The download was corrupted.";
    return [data writeToFile:path atomically:YES] ? nil : @"Could not save the file.";
}

- (NSDictionary *)latestVersion:(NSString *)projectId {
    NSArray *versions = [self api:[NSString stringWithFormat:@"project/%@/version", projectId] query:@{
        @"loaders": @"[\"fabric\"]",
        @"game_versions": [NSString stringWithFormat:@"[\"%@\"]", self.gameVersion]
    }];
    return [versions isKindOfClass:NSArray.class] ? versions.firstObject : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    self.busy = YES;
    NSDictionary *mod = self.results[indexPath.row];
    self.navigationItem.prompt = [NSString stringWithFormat:@"Downloading %@...", mod[@"title"]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [NSFileManager.defaultManager createDirectoryAtPath:self.modsDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSDictionary *version = [self latestVersion:mod[@"project_id"]];
        NSString *error = version ? [self install:version visited:[NSMutableSet set]] : @"No compatible version found.";
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.navigationItem.prompt = nil;
            showDialog(mod[@"title"], error ?: @"Installed.");
        });
    });
}

@end
