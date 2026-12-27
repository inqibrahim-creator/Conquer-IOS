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
    if (self.busy) return;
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
        return;
    }
    if (![version isEqualToString:self.gameVersion]) {
        self.gameVersion = version;
        [self search:@""];
    }

    self.busy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *removed = [self removeDuplicatesKeeping:[NSSet set]];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (removed.count > 0) {
                showDialog(@"Removed duplicate mods", [removed componentsJoinedByString:@"\n"]);
            }
        });
    });
}

// Blocking request, call only off the main thread
- (NSData *)send:(NSMutableURLRequest *)request {
    if (![request.URL.scheme isEqualToString:@"https"]) return nil;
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

- (NSData *)fetch:(NSURL *)url {
    return [self send:[NSMutableURLRequest requestWithURL:url]];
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

- (NSString *)sha1:(NSData *)data {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *sha1 = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        [sha1 appendFormat:@"%02x", digest[i]];
    }
    return sha1;
}

// Keeps one jar per Modrinth project. Jars unknown to Modrinth are never touched.
// Returns the names of the deleted files.
- (NSArray *)removeDuplicatesKeeping:(NSSet *)preferred {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary *paths = [NSMutableDictionary dictionary];
    NSMutableArray *removed = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:self.modsDir error:nil]) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"jar"]) continue;
        NSString *path = [self.modsDir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        NSString *hash = [self sha1:data];
        if (paths[hash]) {
            // Exact copy of another jar
            if ([fm removeItemAtPath:path error:nil]) [removed addObject:name];
        } else {
            paths[hash] = path;
        }
    }
    if (paths.count < 2) return removed;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.modrinth.com/v2/version_files"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"hashes": paths.allKeys, @"algorithm": @"sha1"} options:0 error:nil];
    NSData *response = [self send:request];
    if (!response) return removed;
    NSDictionary *versions = [NSJSONSerialization JSONObjectWithData:response options:0 error:nil];

    // Higher score wins: just installed, then compatible, then newest
    NSString *(^score)(NSString *) = ^NSString *(NSString *hash) {
        NSDictionary *v = versions[hash];
        BOOL compatible = [v[@"game_versions"] containsObject:self.gameVersion] && [v[@"loaders"] containsObject:@"fabric"];
        return [NSString stringWithFormat:@"%d%d%@", [preferred containsObject:hash], compatible, v[@"date_published"]];
    };
    NSMutableDictionary *best = [NSMutableDictionary dictionary];
    for (NSString *hash in versions) {
        NSString *project = versions[hash][@"project_id"];
        NSString *other = best[project];
        if (!other) {
            best[project] = hash;
            continue;
        }
        NSString *loser = hash;
        if ([score(hash) compare:score(other)] == NSOrderedDescending) {
            best[project] = hash;
            loser = other;
        }
        NSString *path = paths[loser];
        if ([fm removeItemAtPath:path error:nil]) [removed addObject:path.lastPathComponent];
    }
    return removed;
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
- (NSString *)install:(NSDictionary *)version visited:(NSMutableSet *)visited hashes:(NSMutableSet *)hashes {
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
        NSString *error = [self install:depVersion visited:visited hashes:hashes];
        if (error) return error;
    }

    NSDictionary *file = [version[@"files"] firstObject];
    for (NSDictionary *candidate in version[@"files"]) {
        if ([candidate[@"primary"] boolValue]) file = candidate;
    }
    if (!file) return @"This mod has no downloadable file.";
    NSString *expected = file[@"hashes"][@"sha1"];
    NSString *path = [self.modsDir stringByAppendingPathComponent:[file[@"filename"] lastPathComponent]];
    NSData *existing = [NSData dataWithContentsOfFile:path];
    if (!existing || ![[self sha1:existing] isEqualToString:expected]) {
        NSData *data = [self fetch:[NSURL URLWithString:file[@"url"]]];
        if (!data) return @"Download failed.";
        if (![[self sha1:data] isEqualToString:expected]) return @"The download was corrupted.";
        if (![data writeToFile:path atomically:YES]) return @"Could not save the file.";
    }
    [hashes addObject:expected];
    return nil;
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
        NSMutableSet *hashes = [NSMutableSet set];
        NSString *error = version ? [self install:version visited:[NSMutableSet set] hashes:hashes] : @"No compatible version found.";
        // Only clean up after a complete install, so a failed one never removes a working mod
        if (!error) [self removeDuplicatesKeeping:hashes];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.navigationItem.prompt = nil;
            showDialog(mod[@"title"], error ?: @"Installed.");
        });
    });
}

@end
