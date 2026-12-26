/*
 * Copyright (C) 2026 Joseph Maloney <pkgdemonteam@gmail.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import "ISController.h"
#import "ISDisks.h"
#import "ISViews.h"
#import "NBAuthorization.h"
#import "NBAuthorizationPanel.h"
#import <GNUstepBase/GNUstep.h>

#include "NBHelperClient.h"
#include "settingshelper_types.h"

#include <math.h>

/* Layout, in points, as the mockup's, spaced as the theme's
   AppearanceMetrics.h says (nextbsd/nextbsd#871). */
#define ISWindowWidth 560.0
#define ISBodyHeight 350.0
#define ISFootHeight 50.0
#define ISMarginX 24.0		/* METRICS_CONTENT_SIDE_MARGIN */
#define ISMarginTop 15.0	/* METRICS_CONTENT_TOP_MARGIN */
#define ISMarginBottom 20.0	/* METRICS_CONTENT_BOTTOM_MARGIN */
#define ISButtonHeight 20.0	/* METRICS_BUTTON_HEIGHT */
#define ISButtonMinWidth 100.0	/* METRICS_BUTTON_MIN_WIDTH */
#define ISButtonGap 12.0	/* METRICS_BUTTON_HORIZ_INTERSPACE */
#define ISIconSide 64.0		/* METRICS_ICON_SIDE */
#define ISLabelGap 8.0		/* METRICS_SPACE_8: a control and its label */
#define ISStackGap 16.0		/* METRICS_SPACE_16: two controls stacked */
#define ISBoxInset 16.0		/* METRICS_SPACE_16: a box's edge and content */
#define ISListTall 236.0
#define ISListShort 168.0

static NSString *const ISRight = @"org.nextbsd.installer";
#define ISTitle NSLocalizedString (@"Installer", @"The app's name, as alert titles")

/* How often the disk list is read again while it shows, and how often
   the install is asked how it's going. */
#define ISRefreshSeconds 3.0
#define ISProgressSeconds 0.5
/* The helper not answering this many times in a row is a failure. */
#define ISMaxMisses 20

/* Where the copy's progress ends (do-install.sh), and roughly how long
   the rest takes. */
#define ISCopyEnd 86
#define ISAfterCopySeconds 20.0

static NSColor *
ISSecondaryColor (void)
{
  return [NSColor colorWithCalibratedRed:0.72 green:0.72 blue:0.75 alpha:1];
}

static NSColor *
ISDisabledColor (void)
{
  return [NSColor colorWithCalibratedRed:0.55 green:0.55 blue:0.58 alpha:1];
}

static NSTextField *
ISLabel (NSRect frame, NSString *text, NSFont *font)
{
  NSTextField *label = AUTORELEASE ([[NSTextField alloc] initWithFrame:frame]);

  [label setStringValue:(text != nil ? text : @"")];
  [label setEditable:NO];
  [label setSelectable:NO];
  [label setBordered:NO];
  [label setBezeled:NO];
  [label setDrawsBackground:NO];
  if (font != nil)
    [label setFont:font];
  return label;
}

/* The smallest disk as sold: the probe's 30,000,000,000 bytes is what a
   "32 GB" stick holds. */
static long
ISNeedGB (unsigned long long need)
{
  long gb = (long) ceil (need / 1e9);

  return gb < 32 ? 32 : gb;
}

static NSFont *
ISTitleFont (void)
{
  return [NSFont boldSystemFontOfSize:18];
}

@interface ISController (Private)
- (void)buildMenu;
- (void)showScreen:(ISScreen)which;
- (NSView *)welcomeView;
- (NSView *)diskView;
- (NSView *)installingView;
- (NSView *)failedView;
- (NSView *)doneView;
- (NSView *)headerWithTitle:(NSString *)title subtitle:(NSString *)subtitle
                      badge:(ISBadge)badge width:(CGFloat)width;
- (NSView *)footWithButtons:(NSArray *)buttons;
- (NSButton *)button:(NSString *)title action:(SEL)action
             primary:(BOOL)primary;
- (BOOL)isUsable:(ISDisk *)disk;
- (NSString *)noteForDisk:(ISDisk *)disk;
- (ISDisk *)chosenDisk;
- (void)takeProbe:(ISProbe *)answer;
- (void)refresh:(NSTimer *)timer;
- (void)probeDone:(NSNotification *)note;
- (void)stopRefreshing;
- (void)updateNext;
- (void)welcomeInstall:(id)sender;
- (void)back:(id)sender;
- (void)next:(id)sender;
- (void)chooseAnotherDisk:(id)sender;
- (void)restart:(id)sender;
- (void)shutDown:(id)sender;
- (void)finish:(int)status;
- (void)poll:(NSTimer *)timer;
- (NSString *)remainingFor:(int)percent phase:(int)phase;
@end

/* The disk list's rows, built in the list's own section below. */
@interface ISController ()
- (void)buildRows;
- (NSInteger)chosenRow;
- (void)reloadRows;
@end

@implementation ISController

- (void)dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [refreshTimer invalidate];
  [progressTimer invalidate];
  RELEASE (window);
  RELEASE (probe);
  RELEASE (disks);
  RELEASE (rows);
  RELEASE (chosen);
  RELEASE (probeTask);
  [super dealloc];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
  NSImage *icon = [NSImage imageNamed:@"Installer.png"];

  if (icon != nil)
    [NSApp setApplicationIconImage:icon];
  [self buildMenu];

  ASSIGN (probe, [ISProbe probe]);
  if (![probe isValid])
    {
      NSRunAlertPanel (ISTitle,
                       @"%@", NSLocalizedString (@"Quit", @""), nil, nil,
                       NSLocalizedString (@"Installer can't find the install "
                                          @"engine (/usr/libexec/nextbsd-installer).",
                                          @""));
      [NSApp terminate:self];
      return;
    }
  [self takeProbe:probe];

  window = [[NSWindow alloc]
      initWithContentRect:NSMakeRect (0, 0, ISWindowWidth,
                                      ISBodyHeight + ISFootHeight)
                styleMask:NSTitledWindowMask | NSClosableWindowMask
                  backing:NSBackingStoreBuffered
                    defer:NO];
  [window setTitle:ISTitle];
  [window setReleasedWhenClosed:NO];
  [window setDelegate:(id)self];
  content = AUTORELEASE ([[ISFlippedView alloc]
                           initWithFrame:NSMakeRect (0, 0, ISWindowWidth,
                                                     ISBodyHeight
                                                     + ISFootHeight)]);
  [window setContentView:content];
  [self showScreen:ISScreenWelcome];
  [window center];
  [window makeKeyAndOrderFront:self];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
  return YES;
}

/* Quitting is harmless only before the disk is erased, and after. */
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app
{
  return screen == ISScreenInstalling ? NSTerminateCancel : NSTerminateNow;
}

- (BOOL)windowShouldClose:(id)sender
{
  return screen == ISScreenWelcome || screen == ISScreenDisk;
}

/* ---- the disk list ---- */

/* The rows: each disk, and under the chosen one what's on it, as the text
   installer lists the partitions under the disk it's on. */
- (void)buildRows
{
  NSMutableArray *list = [NSMutableArray array];
  NSEnumerator *e = [disks objectEnumerator];
  ISDisk *disk;

  while ((disk = [e nextObject]) != nil)
    {
      [list addObject:disk];
      if (chosen == nil || ![[disk device] isEqual:chosen])
        continue;
      if ([[disk volumes] count] > 0)
        [list addObjectsFromArray:[disk volumes]];
      else
        [list addObject:NSLocalizedString (@"No partitions", @"")];
    }
  ASSIGN (rows, list);
}

/* The chosen disk's row, or -1. */
- (NSInteger)chosenRow
{
  NSUInteger i;

  for (i = 0; i < [rows count]; i++)
    {
      id r = [rows objectAtIndex:i];

      if ([r isKindOfClass:[ISDisk class]] && [[r device] isEqual:chosen])
        return i;
    }
  return -1;
}

/* Rebuild the rows and select the chosen disk again. */
- (void)reloadRows
{
  NSInteger row;

  [self buildRows];
  reselecting = YES;
  [table reloadData];
  row = [self chosenRow];
  if (row >= 0)
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:row]
       byExtendingSelection:NO];
  else
    [table deselectAll:self];
  reselecting = NO;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)view
{
  return [rows count];
}

- (id)tableView:(NSTableView *)view
    objectValueForTableColumn:(NSTableColumn *)column
                          row:(NSInteger)row
{
  id r = [rows objectAtIndex:row];
  NSString *which = [column identifier];

  if ([r isKindOfClass:[ISDisk class]])
    {
      ISDisk *disk = r;

      if ([which isEqual:@"icon"])
        return ISDiskImage ([disk isUSB], [self isUsable:disk]
                            ? ISSecondaryColor () : ISDisabledColor ());
      if ([which isEqual:@"note"])
        return [self noteForDisk:disk];
      return [NSString stringWithFormat:@"%@ · %@", [disk model],
                       [disk sizeString]];
    }
  if ([which isEqual:@"icon"])
    return nil;
  /* A branch of the tree: the last one closes it. */
  if ([which isEqual:@"name"])
    {
      NSString *branch = (row + 1 < (NSInteger) [rows count]
                          && ![[rows objectAtIndex:row + 1]
                                isKindOfClass:[ISDisk class]])
        ? @"\u251C\u2500 " : @"\u2514\u2500 ";

      if ([r isKindOfClass:[ISVolume class]])
        return [NSString stringWithFormat:@"%@%@ · %@", branch, [r name],
                         [r sizeString]];
      return [branch stringByAppendingString:r];
    }
  return [r isKindOfClass:[ISVolume class]] ? [r kindString] : @"";
}

- (void)tableView:(NSTableView *)view
  willDisplayCell:(id)cell
   forTableColumn:(NSTableColumn *)column
              row:(NSInteger)row
{
  id r = [rows objectAtIndex:row];

  if (![cell respondsToSelector:@selector (setTextColor:)])
    return;
  if ([r isKindOfClass:[ISDisk class]])
    [cell setTextColor:([self isUsable:r] && ![[column identifier]
                                                isEqual:@"note"])
          ? [NSColor controlTextColor] : ISDisabledColor ()];
  else
    [cell setTextColor:ISSecondaryColor ()];
}

/* The installer's own disk, the current system's and those too small
   are shown, but can't be chosen; nor can the partitions. */
- (BOOL)tableView:(NSTableView *)view shouldSelectRow:(NSInteger)row
{
  id r = [rows objectAtIndex:row];

  return [r isKindOfClass:[ISDisk class]] && [self isUsable:r];
}

- (void)tableViewSelectionDidChange:(NSNotification *)note
{
  NSInteger row = [table selectedRow];
  id r;

  if (reselecting)
    return;
  if (row < 0 || row >= (NSInteger) [rows count])
    return;
  r = [rows objectAtIndex:row];
  if (![r isKindOfClass:[ISDisk class]])
    return;
  if (chosen == nil || ![[r device] isEqual:chosen])
    {
      ASSIGN (chosen, [r device]);
      [self reloadRows];
    }
  [self updateNext];
}

@end

@implementation ISController (Private)

- (void)buildMenu
{
  NSMenu *menu = AUTORELEASE ([[NSMenu alloc] initWithTitle:ISTitle]);
  NSMenu *edit = AUTORELEASE ([[NSMenu alloc] initWithTitle:NSLocalizedString (@"Edit", @"")]);
  id<NSMenuItem> item;

  [menu addItemWithTitle:NSLocalizedString (@"About Installer", @"")
                  action:@selector (orderFrontStandardAboutPanel:)
           keyEquivalent:@""];
  /* The authorization panel's password field takes typing. */
  item = [menu addItemWithTitle:NSLocalizedString (@"Edit", @"") action:NULL keyEquivalent:@""];
  [edit addItemWithTitle:NSLocalizedString (@"Cut", @"") action:@selector (cut:) keyEquivalent:@"x"];
  [edit addItemWithTitle:NSLocalizedString (@"Copy", @"") action:@selector (copy:) keyEquivalent:@"c"];
  [edit addItemWithTitle:NSLocalizedString (@"Paste", @"") action:@selector (paste:)
           keyEquivalent:@"v"];
  [edit addItemWithTitle:NSLocalizedString (@"Select All", @"") action:@selector (selectAll:)
           keyEquivalent:@"a"];
  [menu setSubmenu:edit forItem:item];
  [menu addItemWithTitle:NSLocalizedString (@"Hide", @"") action:@selector (hide:) keyEquivalent:@"h"];
  [menu addItemWithTitle:NSLocalizedString (@"Quit", @"") action:@selector (terminate:)
           keyEquivalent:@"q"];
  [NSApp setMainMenu:menu];
}

- (void)showScreen:(ISScreen)which
{
  NSView *body;
  NSEnumerator *e;
  NSView *old;

  screen = which;
  table = nil;
  bar = nil;
  statusText = nil;
  remainingText = nil;
  e = [[NSArray arrayWithArray:[content subviews]] objectEnumerator];
  while ((old = [e nextObject]) != nil)
    [old removeFromSuperview];
  [window setDefaultButtonCell:nil];

  switch (which)
    {
    case ISScreenWelcome:
      body = [self welcomeView];
      break;
    case ISScreenDisk:
      body = [self diskView];
      break;
    case ISScreenInstalling:
      body = [self installingView];
      break;
    case ISScreenFailed:
      body = [self failedView];
      break;
    case ISScreenDone:
    default:
      body = [self doneView];
      break;
    }
  [content addSubview:body];

  if (which == ISScreenDisk)
    {
      if (refreshTimer == nil)
        refreshTimer = [NSTimer scheduledTimerWithTimeInterval:
                                  ISRefreshSeconds
                                                        target:self
                                                      selector:@selector
                                                        (refresh:)
                                                      userInfo:nil
                                                       repeats:YES];
    }
  else
    [self stopRefreshing];

  /* The close button only while closing is harmless. */
  if ([window respondsToSelector:@selector (standardWindowButton:)])
    [[window standardWindowButton:NSWindowCloseButton]
        setEnabled:(which == ISScreenWelcome || which == ISScreenDisk)];
  [content setNeedsDisplay:YES];
}

- (NSButton *)button:(NSString *)title action:(SEL)action
             primary:(BOOL)primary
{
  NSButton *b = AUTORELEASE ([[NSButton alloc]
                               initWithFrame:NSMakeRect (0, 0,
                                                         ISButtonMinWidth,
                                                         ISButtonHeight)]);
  NSRect f;

  [b setTitle:title];
  [b setTarget:self];
  [b setAction:action];
  [b sizeToFit];
  f = [b frame];
  f.size.width = MAX (ISButtonMinWidth, NSWidth (f) + 24);
  f.size.height = ISButtonHeight;
  [b setFrame:f];
  if (primary)
    {
      [b setKeyEquivalent:@"\r"];
      [window setDefaultButtonCell:[b cell]];
    }
  return b;
}

/* The bar along the bottom: a line, then the buttons from the right. */
- (NSView *)footWithButtons:(NSArray *)buttons
{
  ISFlippedView *foot = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:NSMakeRect
                                         (0, ISBodyHeight, ISWindowWidth,
                                          ISFootHeight)]);
  NSBox *line = AUTORELEASE ([[NSBox alloc]
                               initWithFrame:NSMakeRect (0, 0, ISWindowWidth,
                                                         1)]);
  NSEnumerator *e = [buttons reverseObjectEnumerator];
  NSButton *b;
  CGFloat x = ISWindowWidth - ISMarginX;

  [line setBoxType:NSBoxSeparator];
  [line setTitlePosition:NSNoTitle];
  [foot addSubview:line];
  while ((b = [e nextObject]) != nil)
    {
      x -= NSWidth ([b frame]);
      [b setFrameOrigin:NSMakePoint (x, ISFootHeight - ISMarginBottom
                                        - ISButtonHeight)];
      [foot addSubview:b];
      x -= ISButtonGap;
    }
  return foot;
}

/* The app's icon beside a title and a line under it (Installing, and
   the screens after it). */
- (NSView *)headerWithTitle:(NSString *)title subtitle:(NSString *)subtitle
                      badge:(ISBadge)badge width:(CGFloat)width
{
  ISFlippedView *head = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:NSMakeRect
                                         (ISMarginX, ISMarginTop, width,
                                          76)]);
  ISIconView *icon = AUTORELEASE ([[ISIconView alloc]
                                    initWithFrame:NSMakeRect (0, 0, 68,
                                                              68)]);
  /* The text 16 beyond the 64-point icon, as in an alert; the view is
     wider for the badge. */
  CGFloat x = ISIconSide + ISStackGap;
  NSTextField *label;

  [icon setBadge:badge];
  [head addSubview:icon];
  [head addSubview:ISLabel (NSMakeRect (x, 4, width - x, 26), title,
                            ISTitleFont ())];
  if (subtitle != nil)
    {
      /* Room for two lines of any script's font: Japanese lines are
         taller than Latin ones, and a third line is never needed. */
      label = ISLabel (NSMakeRect (x, 32, width - x, 44), subtitle, nil);
      [[label cell] setWraps:YES];
      [label setTextColor:ISSecondaryColor ()];
      [head addSubview:label];
    }
  return head;
}

/* ---- the screens ---- */

- (NSView *)welcomeView
{
  ISFlippedView *view = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:[content bounds]]);
  CGFloat width = ISWindowWidth - 2 * ISMarginX, y = ISMarginTop + 6;
  NSImageView *icon;
  NSTextField *label;

  icon = AUTORELEASE ([[NSImageView alloc]
                        initWithFrame:NSMakeRect (floor ((ISWindowWidth
                                                          - 72) / 2),
                                                  y, 72, 72)]);
  [icon setImage:[NSApp applicationIconImage]];
  [icon setImageScaling:NSScaleProportionally];
  [icon setEditable:NO];
  [view addSubview:icon];
  y += 72 + 14;
  label = ISLabel (NSMakeRect (ISMarginX, y, width, 26),
                   NSLocalizedString (@"Welcome to NextBSD", @""), ISTitleFont ());
  [label setAlignment:NSCenterTextAlignment];
  [view addSubview:label];
  y += 30;
  label = ISLabel (NSMakeRect (ISMarginX, y, width, 40),
                   [probe isInstalledSystem]
                   ? NSLocalizedString (@"NextBSD is already installed. "
                                        @"Install it on another disk to make "
                                        @"a copy of this system.", @"")
                   : NSLocalizedString (@"Install NextBSD on this computer.", @""), nil);
  [label setAlignment:NSCenterTextAlignment];
  [[label cell] setWraps:YES];
  [label setTextColor:ISSecondaryColor ()];
  [view addSubview:label];

  [view addSubview:[self footWithButtons:
      [NSArray arrayWithObject:[self button:NSLocalizedString (@"Install", @"")
                                     action:@selector (welcomeInstall:)
                                    primary:YES]]]];
  return view;
}

- (NSView *)diskView
{
  ISFlippedView *view = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:[content bounds]]);
  CGFloat width = ISWindowWidth - 2 * ISMarginX, y = ISMarginTop;
  NSEnumerator *e = [disks objectEnumerator];
  ISDisk *disk;
  BOOL any = NO;
  NSScrollView *scroll;
  NSTableColumn *column;
  NSTextField *label;
  NSButton *next;

  while ((disk = [e nextObject]) != nil)
    any |= [self isUsable:disk];

  [view addSubview:ISLabel (NSMakeRect (ISMarginX, y, width, 26),
                            NSLocalizedString (@"Choose a disk", @""), ISTitleFont ())];
  y += 26;
  label = ISLabel (NSMakeRect (ISMarginX, y, width, 20),
                   NSLocalizedString (@"Everything on the selected disk will be erased.", @""), nil);
  [label setTextColor:ISSecondaryColor ()];
  [view addSubview:label];
  y += 20 + ISStackGap;

  scroll = AUTORELEASE ([[NSScrollView alloc]
                          initWithFrame:NSMakeRect (ISMarginX, y, width,
                                                    any ? ISListTall
                                                        : ISListShort)]);
  [scroll setHasVerticalScroller:YES];
  [scroll setBorderType:NSBezelBorder];
  table = AUTORELEASE ([[NSTableView alloc]
                         initWithFrame:[[scroll contentView] bounds]]);
  [table setHeaderView:nil];
  [table setCornerView:nil];
  [table setRowHeight:30];
  if ([table respondsToSelector:@selector (setGridStyleMask:)])
    [table setGridStyleMask:NSTableViewSolidHorizontalGridLineMask];
  else
    [table setDrawsGrid:NO];
  [table setAllowsEmptySelection:YES];
  [table setAllowsMultipleSelection:NO];
  column = AUTORELEASE ([[NSTableColumn alloc] initWithIdentifier:@"icon"]);
  [column setWidth:34];
  [column setMinWidth:34];
  [column setMaxWidth:34];
  [column setDataCell:AUTORELEASE ([[NSImageCell alloc] init])];
  [column setEditable:NO];
  [table addTableColumn:column];
  column = AUTORELEASE ([[NSTableColumn alloc] initWithIdentifier:@"name"]);
  [column setWidth:width - 34 - 170 - 24];
  [column setEditable:NO];
  [column setDataCell:AUTORELEASE ([[ISCenteredCell alloc] init])];
  [table addTableColumn:column];
  column = AUTORELEASE ([[NSTableColumn alloc] initWithIdentifier:@"note"]);
  [column setWidth:170];
  [column setEditable:NO];
  [column setDataCell:AUTORELEASE ([[ISCenteredCell alloc] init])];
  [[column dataCell] setAlignment:NSRightTextAlignment];
  [[column dataCell] setFont:[NSFont systemFontOfSize:11]];
  [table addTableColumn:column];
  [table setDataSource:(id)self];
  [table setDelegate:(id)self];
  [scroll setDocumentView:table];
  [view addSubview:scroll];
  y += NSHeight ([scroll frame]) + ISStackGap;

  if (!any)
    {
      NSBox *box = AUTORELEASE ([[NSBox alloc]
                                  initWithFrame:NSMakeRect (ISMarginX, y,
                                                            width, 44)]);
      NSImageView *warn;
      NSView *inside;

      [box setTitlePosition:NSNoTitle];
      [box setBorderType:NSBezelBorder];
      [box setContentViewMargins:NSZeroSize];
      inside = [box contentView];
      warn = AUTORELEASE ([[NSImageView alloc]
                            initWithFrame:NSMakeRect (ISBoxInset,
                                                      floor ((NSHeight
                                                                  ([inside frame])
                                                                  - 18) / 2),
                                                      18, 18)]);
      [warn setImage:ISWarningImage ()];
      [warn setEditable:NO];
      [inside addSubview:warn];
      label = ISLabel (NSMakeRect (ISBoxInset + 18 + ISLabelGap,
                                   floor ((NSHeight ([inside frame])
                                           - 20) / 2),
                                   width - 2 * ISBoxInset - 18 - ISLabelGap,
                                   20),
                       [probe isInstalledSystem]
                       ? NSLocalizedString (@"Connect another disk to install "
                                            @"NextBSD on it.", @"")
                       : [NSString stringWithFormat:
                            NSLocalizedString (@"No disk is big enough. NextBSD "
                                               @"needs a disk of at least %ld GB.",
                                               @""),
                            ISNeedGB ([probe need])],
                       nil);
      [inside addSubview:label];
      [view addSubview:box];
    }

  next = [self button:NSLocalizedString (@"Next", @"") action:@selector (next:) primary:YES];
  [view addSubview:[self footWithButtons:
      [NSArray arrayWithObjects:[self button:NSLocalizedString (@"Back", @"")
                                      action:@selector (back:)
                                     primary:NO], next, nil]]];
  [self reloadRows];
  [self updateNext];
  return view;
}

- (NSView *)installingView
{
  ISFlippedView *view = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:[content bounds]]);
  CGFloat width = ISWindowWidth - 2 * ISMarginX, y;

  [view addSubview:[self headerWithTitle:NSLocalizedString (@"Installing NextBSD", @"")
                                subtitle:NSLocalizedString (@"This takes a few minutes.", @"")
                                   badge:ISBadgeNone
                                   width:width]];
  y = ISMarginTop + 68 + 26;
  bar = AUTORELEASE ([[ISProgressBar alloc]
                       initWithFrame:NSMakeRect (ISMarginX, y, width, 14)]);
  [bar setDoubleValue:1];
  [view addSubview:bar];
  y += 14 + ISLabelGap;
  statusText = ISLabel (NSMakeRect (ISMarginX, y, width / 2, 18),
                        NSLocalizedString (@"Preparing the disk…", @""),
                        [NSFont systemFontOfSize:11]);
  [statusText setTextColor:ISSecondaryColor ()];
  [view addSubview:statusText];
  remainingText = ISLabel (NSMakeRect (ISMarginX + width / 2, y, width / 2,
                                       18),
                           NSLocalizedString (@"Calculating time remaining…", @""),
                           [NSFont systemFontOfSize:11]);
  [remainingText setAlignment:NSRightTextAlignment];
  [remainingText setTextColor:ISSecondaryColor ()];
  [view addSubview:remainingText];
  return view;
}

- (NSView *)failedView
{
  ISFlippedView *view = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:[content bounds]]);

  [view addSubview:[self headerWithTitle:NSLocalizedString (@"NextBSD couldn’t be "
                                                            @"installed", @"")
                                subtitle:NSLocalizedString (@"Nothing on the disk "
                                                            @"can be used. Try "
                                                            @"again, or choose "
                                                            @"another disk.", @"")
                                   badge:ISBadgeWarning
                                   width:ISWindowWidth - 2 * ISMarginX]];
  [view addSubview:[self footWithButtons:
      [NSArray arrayWithObjects:
                 [self button:NSLocalizedString (@"Choose Another Disk", @"")
                       action:@selector (chooseAnotherDisk:)
                      primary:NO],
                 [self button:NSLocalizedString (@"Try Again", @"") action:@selector (next:)
                      primary:YES], nil]]];
  return view;
}

- (NSView *)doneView
{
  ISFlippedView *view = AUTORELEASE ([[ISFlippedView alloc]
                                       initWithFrame:[content bounds]]);

  NSString *took = nil;
  long secs = (long) round (installSeconds);

  /* How long it took (nextbsd/nextbsd#426), measured here from the start
     to the helper reporting it done. */
  if (installSeconds >= 0)
    took = secs < 60
      ? (secs == 1
         ? NSLocalizedString (@"The installation took 1 second.", @"")
         : [NSString stringWithFormat:
              NSLocalizedString (@"The installation took %ld seconds.", @""),
              secs])
      : [NSString stringWithFormat:
           NSLocalizedString (@"The installation took %ld min %ld s.", @""),
           secs / 60, secs % 60];
  [view addSubview:[self headerWithTitle:NSLocalizedString (@"NextBSD is installed", @"")
                                subtitle:took
                                   badge:ISBadgeDone
                                   width:ISWindowWidth - 2 * ISMarginX]];
  /* As nextbsd-installer: Restart, then Shut Down, in that order. */
  [view addSubview:[self footWithButtons:
      [NSArray arrayWithObjects:
        [self button:NSLocalizedString (@"Restart", @"") action:@selector (restart:) primary:YES],
        [self button:NSLocalizedString (@"Shut Down", @"") action:@selector (shutDown:) primary:NO],
        nil]]];
  return view;
}

/* ---- disks ---- */

- (BOOL)isUsable:(ISDisk *)disk
{
  return ![disk isMedia] && [disk bytes] >= [probe need];
}

- (NSString *)noteForDisk:(ISDisk *)disk
{
  if ([disk isMedia])
    return [probe isInstalledSystem] ? NSLocalizedString (@"This is the current system", @"")
                                     : NSLocalizedString (@"This is the installer", @"");
  if ([disk bytes] < [probe need])
    return NSLocalizedString (@"Too small", @"");
  return @"";
}

- (ISDisk *)chosenDisk
{
  NSEnumerator *e = [disks objectEnumerator];
  ISDisk *disk;

  while ((disk = [e nextObject]) != nil)
    if ([[disk device] isEqual:chosen] && [self isUsable:disk])
      return disk;
  return nil;
}

/* A new answer from the probe: the list follows the disks as they come
   and go, keeping the choice while its disk is there. */
- (void)takeProbe:(ISProbe *)answer
{
  NSEnumerator *e;
  ISDisk *disk;

  if (![answer isValid])
    return;
  ASSIGN (probe, answer);
  ASSIGN (disks, [answer disks]);
  if ([self chosenDisk] == nil)
    {
      DESTROY (chosen);
      e = [disks objectEnumerator];
      while ((disk = [e nextObject]) != nil)
        if ([self isUsable:disk])
          {
            ASSIGN (chosen, [disk device]);
            break;
          }
    }
  if (table != nil)
    {
      BOOL any = NO;

      e = [disks objectEnumerator];
      while ((disk = [e nextObject]) != nil)
        any |= [self isUsable:disk];
      /* Whether the warning shows changes the layout. */
      if (any != (NSHeight ([[table enclosingScrollView] frame])
                  == ISListTall))
        {
          [self showScreen:ISScreenDisk];
          return;
        }
      [self reloadRows];
      [self updateNext];
    }
}

- (void)refresh:(NSTimer *)timer
{
  if (probeTask != nil)
    return;
  ASSIGN (probeTask, [ISProbe probeTask]);
  [[NSNotificationCenter defaultCenter]
      addObserver:self
         selector:@selector (probeDone:)
             name:NSFileHandleReadToEndOfFileCompletionNotification
           object:[[probeTask standardOutput] fileHandleForReading]];
  NS_DURING
    [probeTask launch];
    [[[probeTask standardOutput] fileHandleForReading]
        readToEndOfFileInBackgroundAndNotify];
  NS_HANDLER
    [[NSNotificationCenter defaultCenter]
        removeObserver:self
                  name:NSFileHandleReadToEndOfFileCompletionNotification
                object:nil];
    DESTROY (probeTask);
  NS_ENDHANDLER
}

- (void)probeDone:(NSNotification *)note
{
  NSData *data = [[note userInfo] objectForKey:NSFileHandleNotificationDataItem];

  [[NSNotificationCenter defaultCenter]
      removeObserver:self
                name:NSFileHandleReadToEndOfFileCompletionNotification
              object:[note object]];
  [probeTask waitUntilExit];
  DESTROY (probeTask);
  if (screen == ISScreenDisk && data != nil)
    [self takeProbe:[ISProbe probeWithOutput:data]];
}

- (void)stopRefreshing
{
  [refreshTimer invalidate];
  refreshTimer = nil;
}

- (void)updateNext
{
  NSButtonCell *next = [window defaultButtonCell];

  if (screen == ISScreenDisk && next != nil)
    [next setEnabled:[self chosenDisk] != nil];
}

/* ---- actions ---- */

- (void)welcomeInstall:(id)sender
{
  [self takeProbe:[ISProbe probe]];
  [self showScreen:ISScreenDisk];
  [self takeProbe:probe];
}

- (void)back:(id)sender
{
  [self showScreen:ISScreenWelcome];
}

- (void)chooseAnotherDisk:(id)sender
{
  [self showScreen:ISScreenDisk];
  [self refresh:nil];
}

/* Next, and Try Again: an administrator allows it, then the helper
   erases the disk and installs. */
- (void)next:(id)sender
{
  ISDisk *disk = [self chosenDisk];
  BOOL copy = [probe isInstalledSystem];
  NBAuthorization *auth;
  NSString *reason;
  int status;

  if (disk == nil)
    {
      [self showScreen:ISScreenDisk];
      return;
    }
  reason = [NSString stringWithFormat:
               copy ? NSLocalizedString (@"erase “%@” and copy this system "
                                         @"onto it",
                                         @"What the password panel asks to do, "
                                         @"after “Installer wants to”")
                    : NSLocalizedString (@"erase “%@” and install NextBSD on it",
                                         @"What the password panel asks to do, "
                                         @"after “Installer wants to”"),
               [disk model]];
  auth = [NBAuthorization authorizationWithRight:ISRight];
  if (![NBAuthorizationPanel obtainAuthorization:auth reason:reason
                                       forWindow:window])
    return;
  status = NBHelperInstallStart ([[auth externalForm] bytes],
                                 [[disk device] UTF8String],
                                 copy ? SH_INSTALL_COPY : SH_INSTALL_IMAGE);
  if (status != NBAuthorizationOK)
    {
      NSRunAlertPanel (ISTitle, @"%@", NSLocalizedString (@"OK", @""), nil, nil,
                       status == NBAuthorizationInvalid
                       ? NSLocalizedString (@"This disk can't be used. Choose "
                                            @"another disk.", @"")
                       : [NBAuthorization messageForStatus:status]);
      [self showScreen:ISScreenDisk];
      [self refresh:nil];
      return;
    }

  lastPercent = 0;
  misses = 0;
  copyStart = 0;
  installStart = [NSDate timeIntervalSinceReferenceDate];
  installSeconds = -1;
  [self showScreen:ISScreenInstalling];
  progressTimer = [NSTimer scheduledTimerWithTimeInterval:ISProgressSeconds
                                                   target:self
                                                 selector:@selector (poll:)
                                                 userInfo:nil
                                                  repeats:YES];
}

- (void)poll:(NSTimer *)timer
{
  NSString *phases[] = {
    NSLocalizedString (@"Preparing the disk…", @""),
    NSLocalizedString (@"Copying NextBSD…", @""),
    NSLocalizedString (@"Setting up…", @""),
    NSLocalizedString (@"Finishing…", @"")
  };
  int state, percent, phase, status;

  status = NBHelperInstallProgress (&state, &percent, &phase);
  if (status != NBAuthorizationOK || state == SH_INSTALL_IDLE)
    {
      /* The helper gone, or it no longer knows the install. */
      if (++misses < ISMaxMisses)
        return;
      state = SH_INSTALL_FAILED;
    }
  else
    misses = 0;

  if (state == SH_INSTALL_DONE || state == SH_INSTALL_FAILED)
    {
      [progressTimer invalidate];
      progressTimer = nil;
      installSeconds = [NSDate timeIntervalSinceReferenceDate] - installStart;
      [self showScreen:state == SH_INSTALL_DONE ? ISScreenDone
                                                : ISScreenFailed];
      return;
    }
  if (percent > lastPercent)
    lastPercent = percent;
  [bar setDoubleValue:MAX (1, lastPercent)];
  if (phase >= 0 && phase <= SH_INSTALL_FINISH
      && ![[statusText stringValue] isEqual:phases[phase]])
    [statusText setStringValue:phases[phase]];
  [remainingText setStringValue:[self remainingFor:lastPercent phase:phase]];
}

/* The copy is nearly all of it, and do-install.sh reports it by what has
   reached the disk, so the rate since the copy started says the rest. */
- (NSString *)remainingFor:(int)percent phase:(int)phase
{
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate], left;
  double rate;
  long minutes;

  if (phase > SH_INSTALL_COPYING)
    return NSLocalizedString (@"Less than a minute remaining", @"");
  if (phase < SH_INSTALL_COPYING)
    return NSLocalizedString (@"Calculating time remaining…", @"");
  if (copyStart == 0)
    {
      copyStart = now;
      copyStartPercent = percent;
    }
  if (now - copyStart < 8 || percent <= copyStartPercent)
    return NSLocalizedString (@"Calculating time remaining…", @"");
  rate = (percent - copyStartPercent) / (now - copyStart);
  left = MAX (0, ISCopyEnd - percent) / rate + ISAfterCopySeconds;
  if (left < 60)
    return NSLocalizedString (@"Less than a minute remaining", @"");
  minutes = (long) ceil (left / 60);
  if (minutes == 1)
    return NSLocalizedString (@"About 1 minute remaining", @"");
  return [NSString stringWithFormat:
                     NSLocalizedString (@"About %ld minutes remaining", @""),
                   minutes];
}

- (void)restart:(id)sender
{
  [self finish:NBHelperInstallRestart ()];
}

- (void)shutDown:(id)sender
{
  [self finish:NBHelperInstallShutdown ()];
}

/* The helper restarts or turns off the computer; Installer just quits. */
- (void)finish:(int)status
{
  if (status != NBAuthorizationOK)
    {
      NSRunAlertPanel (ISTitle, @"%@", NSLocalizedString (@"OK", @""), nil, nil,
                       [NBAuthorization messageForStatus:status]);
      return;
    }
  [NSApp terminate:self];
}

@end
