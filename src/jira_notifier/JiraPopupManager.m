#import <Cocoa/Cocoa.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <unistd.h>

static const CGFloat PopupWidth = 380;
static const CGFloat PopupHeight = 170;
static const CGFloat PopupGap = 12;
static const CGFloat ScreenMargin = 24;

@interface PopupButton : NSButton
@property(copy) NSString *issueKey;
@property(copy) NSString *issueURL;
@end

@implementation PopupButton
@end

@interface PopupController : NSObject
@property(strong) NSMutableArray<NSDictionary *> *cards;
- (void)showMessage:(NSDictionary *)message;
@end

@implementation PopupController

- (instancetype)init {
    self = [super init];
    if (self) {
        _cards = [NSMutableArray array];
    }
    return self;
}

- (NSTextField *)label:(NSString *)text
                 frame:(NSRect)frame
                  size:(CGFloat)size
                 color:(NSColor *)color
                  bold:(BOOL)bold {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    label.textColor = color;
    label.backgroundColor = NSColor.clearColor;
    label.bezeled = NO;
    label.editable = NO;
    label.drawsBackground = NO;
    return label;
}

- (NSPanel *)panelForMessage:(NSDictionary *)message {
    NSString *issueKey = message[@"issue_key"];
    NSString *summary = message[@"summary"];
    NSString *issueURL = message[@"issue_url"];

    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, PopupWidth, PopupHeight)
                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.level = NSFloatingWindowLevel;
    panel.floatingPanel = YES;
    panel.hidesOnDeactivate = NO;
    panel.opaque = NO;
    panel.hasShadow = YES;
    panel.backgroundColor = NSColor.clearColor;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary;

    NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, PopupWidth, PopupHeight)];
    content.wantsLayer = YES;
    content.layer.backgroundColor = [NSColor colorWithCalibratedWhite:0.12 alpha:0.98].CGColor;
    content.layer.cornerRadius = 14;
    content.layer.borderWidth = 1;
    content.layer.borderColor = [NSColor colorWithCalibratedWhite:0.38 alpha:1].CGColor;
    panel.contentView = content;

    [content addSubview:[self label:issueKey
                                 frame:NSMakeRect(18, 132, 285, 24)
                                  size:15
                                 color:[NSColor colorWithCalibratedRed:0.54 green:0.71 blue:0.97 alpha:1]
                                  bold:YES]];

    PopupButton *closeButton = [[PopupButton alloc] initWithFrame:NSMakeRect(332, 130, 32, 28)];
    closeButton.issueKey = issueKey;
    closeButton.title = @"×";
    closeButton.font = [NSFont systemFontOfSize:20];
    closeButton.bordered = NO;
    closeButton.contentTintColor = NSColor.whiteColor;
    closeButton.target = self;
    closeButton.action = @selector(dismissCard:);
    [content addSubview:closeButton];

    [content addSubview:[self label:@"New Jira ticket assigned"
                                 frame:NSMakeRect(18, 105, 344, 20)
                                  size:11
                                 color:[NSColor colorWithCalibratedWhite:0.72 alpha:1]
                                  bold:NO]];

    NSTextField *summaryLabel = [self label:summary
                                             frame:NSMakeRect(18, 48, 344, 52)
                                              size:13
                                             color:[NSColor colorWithCalibratedWhite:0.95 alpha:1]
                                              bold:NO];
    summaryLabel.maximumNumberOfLines = 3;
    summaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:summaryLabel];

    PopupButton *openButton = [[PopupButton alloc] initWithFrame:NSMakeRect(250, 12, 112, 30)];
    openButton.issueURL = issueURL;
    openButton.title = @"Open in Jira";
    openButton.bezelStyle = NSBezelStyleRounded;
    openButton.font = [NSFont boldSystemFontOfSize:11];
    openButton.target = self;
    openButton.action = @selector(openTicket:);
    [content addSubview:openButton];

    return panel;
}

- (void)showMessage:(NSDictionary *)message {
    NSString *issueKey = message[@"issue_key"];
    NSUInteger existing = [self.cards indexOfObjectPassingTest:
        ^BOOL(NSDictionary *card, NSUInteger index, BOOL *stop) {
            return [card[@"key"] isEqualToString:issueKey];
        }];
    if (existing != NSNotFound) {
        [self.cards[existing][@"panel"] close];
        [self.cards removeObjectAtIndex:existing];
    }

    NSPanel *panel = [self panelForMessage:message];
    [self.cards addObject:@{@"key": issueKey, @"panel": panel}];
    [self reflow];
    [panel orderFrontRegardless];
}

- (void)dismissCard:(PopupButton *)sender {
    NSUInteger index = [self.cards indexOfObjectPassingTest:
        ^BOOL(NSDictionary *card, NSUInteger cardIndex, BOOL *stop) {
            return [card[@"key"] isEqualToString:sender.issueKey];
        }];
    if (index == NSNotFound) return;
    [self.cards[index][@"panel"] close];
    [self.cards removeObjectAtIndex:index];
    [self reflow];
}

- (void)openTicket:(PopupButton *)sender {
    NSURL *url = [NSURL URLWithString:sender.issueURL];
    if (url) [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)reflow {
    NSScreen *screen = NSScreen.mainScreen;
    if (!screen) return;
    NSRect visible = screen.visibleFrame;
    NSInteger rows = MAX(1, floor((visible.size.height - 2 * ScreenMargin + PopupGap) /
                                  (PopupHeight + PopupGap)));

    [self.cards enumerateObjectsUsingBlock:
        ^(NSDictionary *card, NSUInteger index, BOOL *stop) {
            NSInteger column = index / rows;
            NSInteger row = index % rows;
            CGFloat x = NSMaxX(visible) - ScreenMargin - PopupWidth -
                        column * (PopupWidth + PopupGap);
            CGFloat y = NSMaxY(visible) - ScreenMargin - PopupHeight -
                        row * (PopupHeight + PopupGap);
            [card[@"panel"] setFrameOrigin:NSMakePoint(x, y)];
        }];
}

@end

@interface SocketServer : NSObject
@property(copy) NSString *path;
@property(copy) void (^handler)(NSDictionary *message);
@property int serverFD;
- (instancetype)initWithPath:(NSString *)path handler:(void (^)(NSDictionary *))handler;
- (BOOL)start:(NSError **)error;
@end

@implementation SocketServer

- (instancetype)initWithPath:(NSString *)path handler:(void (^)(NSDictionary *))handler {
    self = [super init];
    if (self) {
        _path = [path copy];
        _handler = [handler copy];
        _serverFD = -1;
    }
    return self;
}

- (NSError *)socketError:(NSString *)operation {
    NSString *description = [NSString stringWithFormat:@"%@ failed: %s", operation, strerror(errno)];
    return [NSError errorWithDomain:@"JiraPopupManager"
                               code:errno
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

- (BOOL)start:(NSError **)error {
    unlink(self.path.fileSystemRepresentation);
    self.serverFD = socket(AF_UNIX, SOCK_STREAM, 0);
    if (self.serverFD < 0) {
        if (error) *error = [self socketError:@"socket"];
        return NO;
    }

    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    const char *path = self.path.fileSystemRepresentation;
    if (strlen(path) >= sizeof(address.sun_path)) {
        if (error) *error = [NSError errorWithDomain:@"JiraPopupManager"
                                                code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"Socket path is too long"}];
        return NO;
    }
    strlcpy(address.sun_path, path, sizeof(address.sun_path));
    socklen_t length = (socklen_t)(sizeof(address.sun_family) + strlen(path) + 1);
    if (bind(self.serverFD, (struct sockaddr *)&address, length) != 0) {
        if (error) *error = [self socketError:@"bind"];
        return NO;
    }
    chmod(path, S_IRUSR | S_IWUSR);
    if (listen(self.serverFD, 16) != 0) {
        if (error) *error = [self socketError:@"listen"];
        return NO;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self acceptLoop];
    });
    return YES;
}

- (void)acceptLoop {
    while (YES) {
        int clientFD = accept(self.serverFD, NULL, NULL);
        if (clientFD < 0) continue;
        [self handleClient:clientFD];
        close(clientFD);
    }
}

- (void)writeResponse:(const char *)response toClient:(int)clientFD {
    write(clientFD, response, strlen(response));
}

- (void)handleClient:(int)clientFD {
    NSMutableData *data = [NSMutableData data];
    uint8_t buffer[4096];
    while (data.length < 65536) {
        ssize_t count = read(clientFD, buffer, sizeof(buffer));
        if (count <= 0) break;
        [data appendBytes:buffer length:(NSUInteger)count];
        if (memchr(buffer, '\n', (size_t)count)) break;
    }

    const void *newline = memchr(data.bytes, '\n', data.length);
    if (newline) {
        NSUInteger length = (const uint8_t *)newline - (const uint8_t *)data.bytes;
        [data setLength:length];
    }

    NSError *jsonError = nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (![object isKindOfClass:NSDictionary.class]) {
        [self writeResponse:"ERROR" toClient:clientFD];
        return;
    }
    NSDictionary *message = object;
    NSArray *required = @[@"issue_key", @"summary", @"issue_url"];
    for (NSString *key in required) {
        if (![message[key] isKindOfClass:NSString.class] || [message[key] length] == 0) {
            [self writeResponse:"ERROR" toClient:clientFD];
            return;
        }
    }

    dispatch_semaphore_t displayed = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.handler(message);
        dispatch_semaphore_signal(displayed);
    });
    if (dispatch_semaphore_wait(displayed, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
        [self writeResponse:"ERROR" toClient:clientFD];
        return;
    }
    [self writeResponse:"OK" toClient:clientFD];
}

@end

static NSString *SocketPathFromArguments(void) {
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    NSUInteger marker = [arguments indexOfObject:@"--socket"];
    if (marker == NSNotFound || marker + 1 >= arguments.count) return nil;
    return arguments[marker + 1];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *socketPath = SocketPathFromArguments();
        if (!socketPath) {
            fprintf(stderr, "Usage: JiraPopupManager --socket PATH\n");
            return 2;
        }

        signal(SIGPIPE, SIG_IGN);
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        PopupController *controller = [[PopupController alloc] init];
        SocketServer *server = [[SocketServer alloc]
            initWithPath:socketPath
                 handler:^(NSDictionary *message) {
                     [controller showMessage:message];
                 }];
        NSError *error = nil;
        if (![server start:&error]) {
            fprintf(stderr, "Could not start popup manager: %s\n",
                    error.localizedDescription.UTF8String);
            return 1;
        }

        [application run];
        (void)server;
    }
    return 0;
}

