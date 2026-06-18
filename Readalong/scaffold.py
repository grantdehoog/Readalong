#!/usr/bin/env python3
"""Deterministically scaffold the Readalong tvOS Xcode project.

Generates Readalong.xcodeproj (single tvOS app target, synchronized source folder)
and the Assets.xcassets (cover imagesets + accent). Copies bundled audio + sync.
Does not touch hand-written Swift sources. Re-runnable.
"""
import json, os, shutil

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "Readalong")                 # synchronized source folder
ASSETS = os.path.join(SRC, "Assets.xcassets")
RES = os.path.join(SRC, "Resources")
COVERS = os.path.join(ROOT, "_covers")
AUDIO = os.path.join(ROOT, "_audio")
PROJ = os.path.join(ROOT, "Readalong.xcodeproj")

os.makedirs(SRC, exist_ok=True)
os.makedirs(RES, exist_ok=True)

def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(obj, f, indent=2)

# -------- asset catalog (covers + accent) --------
if os.path.isdir(ASSETS):
    shutil.rmtree(ASSETS)
os.makedirs(ASSETS, exist_ok=True)
write_json(os.path.join(ASSETS, "Contents.json"), {"info": {"author": "xcode", "version": 1}})

covers = {
    "cover_california_spring": "california_spring.jpg",
    "cover_sierra_nevada":     "sierra_nevada.jpg",
}
for name, raw in covers.items():
    srcimg = os.path.join(COVERS, raw)
    if not os.path.exists(srcimg):
        print("WARN missing cover", raw); continue
    iset = os.path.join(ASSETS, name + ".imageset")
    os.makedirs(iset, exist_ok=True)
    shutil.copy(srcimg, os.path.join(iset, raw))
    write_json(os.path.join(iset, "Contents.json"), {
        "images": [{"idiom": "universal", "filename": raw}],
        "info": {"author": "xcode", "version": 1},
    })

accent = os.path.join(ASSETS, "AccentColor.colorset")
os.makedirs(accent, exist_ok=True)
write_json(os.path.join(accent, "Contents.json"), {
    "colors": [{"idiom": "universal",
                "color": {"color-space": "srgb",
                          "components": {"red": "0.396", "green": "0.819", "blue": "1.0", "alpha": "1.0"}}}],
    "info": {"author": "xcode", "version": 1},
})

# -------- tvOS Brand Assets (App Icon + Top Shelf) --------
ICONS = os.path.join(ROOT, "_icons")
INFO = {"author": "xcode", "version": 1}
if os.path.isdir(ICONS):
    brand = os.path.join(ASSETS, "App Icon & Top Shelf Image.brandassets")
    os.makedirs(brand, exist_ok=True)
    write_json(os.path.join(brand, "Contents.json"), {
        "assets": [
            {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
            {"filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
            {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
            {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
        ], "info": INFO})

    def imagestack(stack_name, layers):
        # layers: list of (LayerName, filename) ordered front→back
        stack = os.path.join(brand, stack_name)
        os.makedirs(stack, exist_ok=True)
        write_json(os.path.join(stack, "Contents.json"),
                   {"layers": [{"filename": f"{n}.imagestacklayer"} for n, _ in layers], "info": INFO})
        for layer_name, fname in layers:
            layer = os.path.join(stack, f"{layer_name}.imagestacklayer")
            content = os.path.join(layer, "Content.imageset")
            os.makedirs(content, exist_ok=True)
            write_json(os.path.join(layer, "Contents.json"), {"info": INFO})
            shutil.copy(os.path.join(ICONS, fname), os.path.join(content, fname))
            write_json(os.path.join(content, "Contents.json"),
                       {"images": [{"idiom": "tv", "scale": "1x", "filename": fname}], "info": INFO})

    def imageset(set_name, fname):
        s = os.path.join(brand, set_name)
        os.makedirs(s, exist_ok=True)
        shutil.copy(os.path.join(ICONS, fname), os.path.join(s, fname))
        write_json(os.path.join(s, "Contents.json"),
                   {"images": [{"idiom": "tv", "scale": "1x", "filename": fname}], "info": INFO})

    imagestack("App Icon.imagestack", [("Front", "front_small.png"), ("Back", "back_small.png")])
    imagestack("App Icon - App Store.imagestack", [("Front", "front_large.png"), ("Back", "back_large.png")])
    imageset("Top Shelf Image.imageset", "topshelf_1x.png")
    imageset("Top Shelf Image Wide.imageset", "topshelf_wide_1x.png")

    logo_src = os.path.join(ICONS, "readalong_logo.png")
    if os.path.exists(logo_src):
        logo_set = os.path.join(ASSETS, "readalong_logo.imageset")
        os.makedirs(logo_set, exist_ok=True)
        shutil.copy(logo_src, os.path.join(logo_set, "readalong_logo.png"))
        write_json(os.path.join(logo_set, "Contents.json"), {
            "images": [{"idiom": "universal", "filename": "readalong_logo.png"}],
            "info": INFO,
        })

# -------- copy bundled audio + sync into Resources --------
for f in os.listdir(AUDIO) if os.path.isdir(AUDIO) else []:
    if f.endswith((".wav", ".json")):
        shutil.copy(os.path.join(AUDIO, f), os.path.join(RES, f))

# -------- partial Info.plist (merged with the generated one) --------
INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>UIBackgroundModes</key>
	<array>
		<string>audio</string>
	</array>
	<key>NSLocalNetworkUsageDescription</key>
	<string>Readalong runs a temporary local web server so you can upload audiobook packages from a computer or phone on your Wi-Fi.</string>
	<key>ITSAppUsesNonExemptEncryption</key>
	<false/>
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsLocalNetworking</key>
		<true/>
	</dict>
</dict>
</plist>
"""
with open(os.path.join(ROOT, "Info.plist"), "w") as f:
    f.write(INFO_PLIST)

# -------- pbxproj --------
def uid(n): return ("READALONG%015X" % n)[:24].upper()
keys = ["syncGroup","mainGroup","productsGroup","productRef","target","project",
        "sources","frameworks","resources","cfgListProj","cfgListTarget",
        "cfgProjDebug","cfgProjRelease","cfgTargetDebug","cfgTargetRelease",
        # unit-test target
        "testSyncGroup","testTarget","testProductRef","testSources","testFrameworks",
        "testResources","testCfgList","testCfgDebug","testCfgRelease","testDep","testProxy"]
ids = {k: uid(i+1) for i, k in enumerate(keys)}

BUNDLE_ID = "com.readalong.tv"
DEPLOY = "26.0"
# Apple Developer Team ID (10 chars, e.g. "AB12CD34EF"). Find it at
# developer.apple.com/account -> Membership details. Set it here, or export
# READALONG_TEAM_ID before running. Leave "" to pick your team manually in
# Xcode's Signing & Capabilities tab (note: re-running this script would then
# clear that choice, so prefer setting it here once you have it).
DEVELOPMENT_TEAM = os.environ.get("READALONG_TEAM_ID", "")
team_line = f"\n\t\t\t\tDEVELOPMENT_TEAM = {DEVELOPMENT_TEAM};" if DEVELOPMENT_TEAM else ""

common_target = f'''				ASSETCATALOG_COMPILER_APPICON_NAME = "App Icon & Top Shelf Image";
				ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;
				CODE_SIGN_STYLE = Automatic;
				CURRENT_PROJECT_VERSION = 1;
				ENABLE_PREVIEWS = YES;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_FILE = Info.plist;
				INFOPLIST_KEY_CFBundleDisplayName = Readalong;
				MARKETING_VERSION = 1.0;
				PRODUCT_BUNDLE_IDENTIFIER = {BUNDLE_ID};
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = appletvos;
				SWIFT_EMIT_LOC_STRINGS = YES;
				SWIFT_VERSION = 5.0;
				TARGETED_DEVICE_FAMILY = 3;
				TVOS_DEPLOYMENT_TARGET = {DEPLOY};{team_line}'''

common_proj = ('''				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				ENABLE_STRICT_OBJC_MSGSEND = YES;
				GCC_NO_COMMON_BLOCKS = YES;
				SDKROOT = appletvos;
				SWIFT_VERSION = 5.0;
				TVOS_DEPLOYMENT_TARGET = ''' + DEPLOY + ";")

# Build settings for the unit-test bundle (hosted in the app so `@testable import`
# can see the app's internal types).
common_test = f'''				BUNDLE_LOADER = "$(TEST_HOST)";
				CODE_SIGN_STYLE = Automatic;
				CURRENT_PROJECT_VERSION = 1;
				GENERATE_INFOPLIST_FILE = YES;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
					"@loader_path/Frameworks",
				);
				MARKETING_VERSION = 1.0;
				PRODUCT_BUNDLE_IDENTIFIER = {BUNDLE_ID}.tests;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = appletvos;
				SWIFT_EMIT_LOC_STRINGS = NO;
				SWIFT_VERSION = 5.0;
				TARGETED_DEVICE_FAMILY = 3;
				TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Readalong.app/Readalong";
				TVOS_DEPLOYMENT_TARGET = {DEPLOY};{team_line}'''

# All new pbxproj objects for the test target, injected as one block. pbxproj is a
# flat object graph, so grouping/order doesn't matter to Xcode.
test_objects = f'''		{ids['testSyncGroup']} /* ReadalongTests */ = {{
			isa = PBXFileSystemSynchronizedRootGroup;
			path = ReadalongTests;
			sourceTree = "<group>";
		}};
		{ids['testFrameworks']} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{ids['testSources']} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{ids['testResources']} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{ids['testTarget']} /* ReadalongTests */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {ids['testCfgList']} /* Build configuration list for PBXNativeTarget "ReadalongTests" */;
			buildPhases = (
				{ids['testSources']} /* Sources */,
				{ids['testFrameworks']} /* Frameworks */,
				{ids['testResources']} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
				{ids['testDep']} /* PBXTargetDependency */,
			);
			fileSystemSynchronizedGroups = (
				{ids['testSyncGroup']} /* ReadalongTests */,
			);
			name = ReadalongTests;
			productName = ReadalongTests;
			productReference = {ids['testProductRef']} /* ReadalongTests.xctest */;
			productType = "com.apple.product-type.bundle.unit-test";
		}};
		{ids['testProductRef']} /* ReadalongTests.xctest */ = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = ReadalongTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};
		{ids['testProxy']} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {ids['project']} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {ids['target']};
			remoteInfo = Readalong;
		}};
		{ids['testDep']} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {ids['target']} /* Readalong */;
			targetProxy = {ids['testProxy']} /* PBXContainerItemProxy */;
		}};
		{ids['testCfgDebug']} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_test}
			}};
			name = Debug;
		}};
		{ids['testCfgRelease']} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_test}
			}};
			name = Release;
		}};
		{ids['testCfgList']} /* Build configuration list for PBXNativeTarget "ReadalongTests" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{ids['testCfgDebug']} /* Debug */,
				{ids['testCfgRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Debug;
		}};
'''

pbx = f'''// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 77;
	objects = {{

/* Begin PBXFileSystemSynchronizedRootGroup section */
		{ids['syncGroup']} /* Readalong */ = {{
			isa = PBXFileSystemSynchronizedRootGroup;
			path = Readalong;
			sourceTree = "<group>";
		}};
/* End PBXFileSystemSynchronizedRootGroup section */

/* Begin PBXFrameworksBuildPhase section */
		{ids['frameworks']} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{ids['mainGroup']} = {{
			isa = PBXGroup;
			children = (
				{ids['syncGroup']} /* Readalong */,
				{ids['testSyncGroup']} /* ReadalongTests */,
				{ids['productsGroup']} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{ids['productsGroup']} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{ids['productRef']} /* Readalong.app */,
				{ids['testProductRef']} /* ReadalongTests.xctest */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{ids['target']} /* Readalong */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {ids['cfgListTarget']} /* Build configuration list for PBXNativeTarget "Readalong" */;
			buildPhases = (
				{ids['sources']} /* Sources */,
				{ids['frameworks']} /* Frameworks */,
				{ids['resources']} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			fileSystemSynchronizedGroups = (
				{ids['syncGroup']} /* Readalong */,
			);
			name = Readalong;
			productName = Readalong;
			productReference = {ids['productRef']} /* Readalong.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{ids['project']} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 2650;
				LastUpgradeCheck = 2650;
				TargetAttributes = {{
					{ids['target']} = {{
						CreatedOnToolsVersion = 26.5;
					}};
					{ids['testTarget']} = {{
						CreatedOnToolsVersion = 26.5;
						TestTargetID = {ids['target']};
					}};
				}};
			}};
			buildConfigurationList = {ids['cfgListProj']} /* Build configuration list for PBXProject "Readalong" */;
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {ids['mainGroup']};
			minimizedProjectReferenceProxies = 1;
			preferredProjectObjectVersion = 77;
			productRefGroup = {ids['productsGroup']} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{ids['target']} /* Readalong */,
				{ids['testTarget']} /* ReadalongTests */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{ids['resources']} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{ids['sources']} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXFileReference section */
		{ids['productRef']} /* Readalong.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Readalong.app; sourceTree = BUILT_PRODUCTS_DIR; }};
/* End PBXFileReference section */

/* Begin XCBuildConfiguration section */
		{ids['cfgProjDebug']} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_proj}
				DEBUG_INFORMATION_FORMAT = dwarf;
				ENABLE_TESTABILITY = YES;
				GCC_OPTIMIZATION_LEVEL = 0;
				ONLY_ACTIVE_ARCH = YES;
				SWIFT_ACTIVE_COMPILATION_CONDITIONS = "DEBUG $(inherited)";
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
			}};
			name = Debug;
		}};
		{ids['cfgProjRelease']} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_proj}
				DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
				SWIFT_COMPILATION_MODE = wholemodule;
			}};
			name = Release;
		}};
		{ids['cfgTargetDebug']} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target}
			}};
			name = Debug;
		}};
		{ids['cfgTargetRelease']} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target}
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{ids['cfgListProj']} /* Build configuration list for PBXProject "Readalong" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{ids['cfgProjDebug']} /* Debug */,
				{ids['cfgProjRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{ids['cfgListTarget']} /* Build configuration list for PBXNativeTarget "Readalong" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{ids['cfgTargetDebug']} /* Debug */,
				{ids['cfgTargetRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */

/* Begin Readalong test target objects */
{test_objects}/* End Readalong test target objects */
	}};
	rootObject = {ids['project']} /* Project object */;
}}
'''

os.makedirs(PROJ, exist_ok=True)
with open(os.path.join(PROJ, "project.pbxproj"), "w") as f:
    f.write(pbx)

# -------- shared scheme (so `xcodebuild -scheme Readalong test` finds the tests) --------
SCHEME_DIR = os.path.join(PROJ, "xcshareddata", "xcschemes")
os.makedirs(SCHEME_DIR, exist_ok=True)
scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2650" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids['target']}" BuildableName="Readalong.app" BlueprintName="Readalong" ReferencedContainer="container:Readalong.xcodeproj"></BuildableReference>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids['testTarget']}" BuildableName="ReadalongTests.xctest" BlueprintName="ReadalongTests" ReferencedContainer="container:Readalong.xcodeproj"></BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids['testTarget']}" BuildableName="ReadalongTests.xctest" BlueprintName="ReadalongTests" ReferencedContainer="container:Readalong.xcodeproj"></BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids['target']}" BuildableName="Readalong.app" BlueprintName="Readalong" ReferencedContainer="container:Readalong.xcodeproj"></BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids['target']}" BuildableName="Readalong.app" BlueprintName="Readalong" ReferencedContainer="container:Readalong.xcodeproj"></BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"></AnalyzeAction>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"></ArchiveAction>
</Scheme>
'''
with open(os.path.join(SCHEME_DIR, "Readalong.xcscheme"), "w") as f:
    f.write(scheme)

print("Readalong scaffold complete.")
print("  project:", PROJ)
print("  covers:", len(covers), " resources:", os.listdir(RES))
