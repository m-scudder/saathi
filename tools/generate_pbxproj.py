#!/usr/bin/env python3
"""Generates Saathi.xcodeproj/project.pbxproj.

The project uses Xcode 16 "folder-synchronized" groups (objectVersion 77):
every file inside SaathiPhone/ and SaathiWatch/ is compiled into its target
automatically, so adding a Swift file never requires touching the project.
Re-run this script only if you change targets or build settings:

    python3 tools/generate_pbxproj.py
"""
import hashlib
import os

def oid(name):
    return hashlib.md5(name.encode()).hexdigest()[:24].upper()

ID = {k: oid(k) for k in [
    "project", "mainGroup", "productsGroup", "configGroup",
    "phoneGroup", "watchGroup", "corePkgRef", "xcconfigRef", "watchPlistRef", "phonePlistRef",
    "phoneProduct", "watchProduct",
    "phoneTarget", "watchTarget",
    "phoneSources", "phoneFrameworks", "phoneResources", "phoneEmbedWatch",
    "watchSources", "watchFrameworks", "watchResources",
    "phoneCoreBuildFile", "watchCoreBuildFile", "embedWatchBuildFile",
    "phoneCoreDep", "watchCoreDep", "localPkg",
    "whisperPkg", "phoneWhisperDep", "phoneWhisperBuildFile",
    "mlxLMPkg", "transformersPkg",
    "watchDep", "watchDepProxy",
    "projectConfigList", "projectDebug", "projectRelease",
    "phoneConfigList", "phoneDebug", "phoneRelease",
    "watchConfigList", "watchDebug", "watchRelease",
]}

# Extra remote packages linked into the iPhone app (on-device language model).
# (id key, package name, repository URL, requirement kind, minimum version)
REMOTE_PACKAGES = [
    ("mlxLMPkg", "mlx-swift-lm", "https://github.com/ml-explore/mlx-swift-lm", "upToNextMinorVersion", "3.33.0"),
    ("transformersPkg", "swift-transformers", "https://github.com/huggingface/swift-transformers", "upToNextMinorVersion", "1.4.0"),
]
# (product, package id key)
PHONE_PRODUCTS = [
    ("MLXLLM", "mlxLMPkg"),
    ("MLXLMCommon", "mlxLMPkg"),
    ("MLXGuidedGeneration", "mlxLMPkg"),
    ("Tokenizers", "transformersPkg"),
]
for product, _ in PHONE_PRODUCTS:
    ID[f"phoneDep.{product}"] = oid(f"phoneDep.{product}")
    ID[f"phoneBuildFile.{product}"] = oid(f"phoneBuildFile.{product}")
PKG_NAME = {key: name for key, name, *_ in REMOTE_PACKAGES}

EXTRA_BUILD_FILES = "".join(
    f"\t\t{ID[f'phoneBuildFile.{p}']} /* {p} in Frameworks */ = {{isa = PBXBuildFile; productRef = {ID[f'phoneDep.{p}']} /* {p} */; }};\n"
    for p, _ in PHONE_PRODUCTS)
EXTRA_FRAMEWORK_FILES = "".join(f"\t\t\t\t{ID[f'phoneBuildFile.{p}']} /* {p} in Frameworks */,\n" for p, _ in PHONE_PRODUCTS)
EXTRA_PRODUCT_DEPS = "".join(f"\t\t\t\t{ID[f'phoneDep.{p}']} /* {p} */,\n" for p, _ in PHONE_PRODUCTS)
EXTRA_PACKAGE_REFS = "".join(
    f'\t\t\t\t{ID[key]} /* XCRemoteSwiftPackageReference "{name}" */,\n' for key, name, *_ in REMOTE_PACKAGES)
EXTRA_REMOTE_PACKAGES = "".join(
    f'''\t\t{ID[key]} /* XCRemoteSwiftPackageReference "{name}" */ = {{
\t\t\tisa = XCRemoteSwiftPackageReference;
\t\t\trepositoryURL = "{url}";
\t\t\trequirement = {{
\t\t\t\tkind = {kind};
\t\t\t\tminimumVersion = {version};
\t\t\t}};
\t\t}};
''' for key, name, url, kind, version in REMOTE_PACKAGES)
EXTRA_PRODUCT_DEPENDENCIES = "".join(
    f'''\t\t{ID[f"phoneDep.{p}"]} /* {p} */ = {{
\t\t\tisa = XCSwiftPackageProductDependency;
\t\t\tpackage = {ID[key]} /* XCRemoteSwiftPackageReference "{PKG_NAME[key]}" */;
\t\t\tproductName = {p};
\t\t}};
''' for p, key in PHONE_PRODUCTS)

def settings(d, indent=4):
    pad = "\t" * indent
    out = []
    for k in sorted(d):
        v = d[k]
        if isinstance(v, list):
            items = "".join(f'{pad}\t"{x}",\n' for x in v)
            out.append(f"{pad}{k} = (\n{items}{pad});\n")
        else:
            out.append(f"{pad}{k} = {quote(v)};\n")
    return "".join(out)

def quote(v):
    v = str(v)
    safe = all(c.isalnum() or c in "._/" for c in v) and v != ""
    return v if safe else '"' + v.replace('"', '\\"') + '"'

project_common = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "COPY_PHASE_STRIP": "NO",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "GCC_C_LANGUAGE_STANDARD": "gnu17",
    "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
    "WATCHOS_DEPLOYMENT_TARGET": "10.0",
    "SWIFT_VERSION": "6.0",
    "SWIFT_STRICT_CONCURRENCY": "complete",
}
project_debug = dict(project_common, **{
    "DEBUG_INFORMATION_FORMAT": "dwarf",
    "ENABLE_TESTABILITY": "YES",
    "GCC_OPTIMIZATION_LEVEL": "0",
    "GCC_PREPROCESSOR_DEFINITIONS": ["DEBUG=1", "$(inherited)"],
    "ONLY_ACTIVE_ARCH": "YES",
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)",
    "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
})
project_release = dict(project_common, **{
    "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
    "ENABLE_NS_ASSERTIONS": "NO",
    "SWIFT_COMPILATION_MODE": "wholemodule",
    "VALIDATE_PRODUCT": "YES",
})

MIC = "Saathi records audio all day on your Apple Watch for your personal notes."
SPEECH = "Saathi turns your recordings into text on this iPhone so you can read, search and ask about your day."

phone = {
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "1",
    "MARKETING_VERSION": "0.1",
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
    "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
    "GENERATE_INFOPLIST_FILE": "YES",
    "INFOPLIST_FILE": "Config/SaathiPhone-Info.plist",
    "INFOPLIST_KEY_CFBundleDisplayName": "Saathi",
    "INFOPLIST_KEY_NSMicrophoneUsageDescription": MIC,
    "INFOPLIST_KEY_NSSpeechRecognitionUsageDescription": SPEECH,
    "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": "YES",
    "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents": "YES",
    "INFOPLIST_KEY_UILaunchScreen_Generation": "YES",
    "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone": "UIInterfaceOrientationPortrait",
    "INFOPLIST_KEY_UIFileSharingEnabled": "YES",
    "INFOPLIST_KEY_LSSupportsOpeningDocumentsInPlace": "YES",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
    "PRODUCT_BUNDLE_IDENTIFIER": "$(SAATHI_BUNDLE_ID_PREFIX).saathi",
    "PRODUCT_NAME": "Saathi",
    "SDKROOT": "iphoneos",
    "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
    "SUPPORTS_MACCATALYST": "NO",
    "TARGETED_DEVICE_FAMILY": "1",
    "SWIFT_EMIT_LOC_STRINGS": "YES",
}
watch = {
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "1",
    "MARKETING_VERSION": "0.1",
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
    "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
    "GENERATE_INFOPLIST_FILE": "YES",
    "INFOPLIST_FILE": "Config/SaathiWatch-Info.plist",
    "INFOPLIST_KEY_CFBundleDisplayName": "Saathi",
    "INFOPLIST_KEY_NSMicrophoneUsageDescription": MIC,
    "INFOPLIST_KEY_UISupportedInterfaceOrientations": "UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown",
    "INFOPLIST_KEY_WKCompanionAppBundleIdentifier": "$(SAATHI_BUNDLE_ID_PREFIX).saathi",
    "INFOPLIST_KEY_WKRunsIndependentlyOfCompanionApp": "NO",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
    "PRODUCT_BUNDLE_IDENTIFIER": "$(SAATHI_BUNDLE_ID_PREFIX).saathi.watchkitapp",
    "PRODUCT_NAME": "SaathiWatch",
    "SDKROOT": "watchos",
    "SKIP_INSTALL": "YES",
    "SUPPORTED_PLATFORMS": "watchos watchsimulator",
    "TARGETED_DEVICE_FAMILY": "4",
    "SWIFT_EMIT_LOC_STRINGS": "YES",
}

def config(id_, name, s, base=None):
    b = f"\t\t\tbaseConfigurationReference = {ID['xcconfigRef']} /* Shared.xcconfig */;\n" if base else ""
    return (f"\t\t{id_} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n{b}"
            f"\t\t\tbuildSettings = {{\n{settings(s)}\t\t\t}};\n\t\t\tname = {name};\n\t\t}};\n")

I = ID
text = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 77;
	objects = {{

/* Begin PBXBuildFile section */
		{I['phoneCoreBuildFile']} /* RecorderCore in Frameworks */ = {{isa = PBXBuildFile; productRef = {I['phoneCoreDep']} /* RecorderCore */; }};
		{I['phoneWhisperBuildFile']} /* WhisperKit in Frameworks */ = {{isa = PBXBuildFile; productRef = {I['phoneWhisperDep']} /* WhisperKit */; }};
{EXTRA_BUILD_FILES}		{I['watchCoreBuildFile']} /* RecorderCore in Frameworks */ = {{isa = PBXBuildFile; productRef = {I['watchCoreDep']} /* RecorderCore */; }};
		{I['embedWatchBuildFile']} /* SaathiWatch.app in Embed Watch Content */ = {{isa = PBXBuildFile; fileRef = {I['watchProduct']} /* SaathiWatch.app */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
		{I['watchDepProxy']} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {I['project']} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {I['watchTarget']};
			remoteInfo = SaathiWatch;
		}};
/* End PBXContainerItemProxy section */

/* Begin PBXCopyFilesBuildPhase section */
		{I['phoneEmbedWatch']} /* Embed Watch Content */ = {{
			isa = PBXCopyFilesBuildPhase;
			buildActionMask = 2147483647;
			dstPath = "$(CONTENTS_FOLDER_PATH)/Watch";
			dstSubfolderSpec = 16;
			files = (
				{I['embedWatchBuildFile']} /* SaathiWatch.app in Embed Watch Content */,
			);
			name = "Embed Watch Content";
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXFileReference section */
		{I['phoneProduct']} /* Saathi.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Saathi.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{I['watchProduct']} /* SaathiWatch.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = SaathiWatch.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{I['xcconfigRef']} /* Shared.xcconfig */ = {{isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Shared.xcconfig; sourceTree = "<group>"; }};
		{I['watchPlistRef']} /* SaathiWatch-Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "SaathiWatch-Info.plist"; sourceTree = "<group>"; }};
		{I['phonePlistRef']} /* SaathiPhone-Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "SaathiPhone-Info.plist"; sourceTree = "<group>"; }};
		{I['corePkgRef']} /* RecorderCore */ = {{isa = PBXFileReference; lastKnownFileType = wrapper; path = RecorderCore; sourceTree = "<group>"; }};
/* End PBXFileReference section */

/* Begin PBXFileSystemSynchronizedRootGroup section */
		{I['phoneGroup']} /* SaathiPhone */ = {{isa = PBXFileSystemSynchronizedRootGroup; path = SaathiPhone; sourceTree = "<group>"; }};
		{I['watchGroup']} /* SaathiWatch */ = {{isa = PBXFileSystemSynchronizedRootGroup; path = SaathiWatch; sourceTree = "<group>"; }};
/* End PBXFileSystemSynchronizedRootGroup section */

/* Begin PBXFrameworksBuildPhase section */
		{I['phoneFrameworks']} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{I['phoneCoreBuildFile']} /* RecorderCore in Frameworks */,
				{I['phoneWhisperBuildFile']} /* WhisperKit in Frameworks */,
{EXTRA_FRAMEWORK_FILES}			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{I['watchFrameworks']} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{I['watchCoreBuildFile']} /* RecorderCore in Frameworks */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{I['mainGroup']} = {{
			isa = PBXGroup;
			children = (
				{I['corePkgRef']} /* RecorderCore */,
				{I['phoneGroup']} /* SaathiPhone */,
				{I['watchGroup']} /* SaathiWatch */,
				{I['configGroup']} /* Config */,
				{I['productsGroup']} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{I['configGroup']} /* Config */ = {{
			isa = PBXGroup;
			children = (
				{I['xcconfigRef']} /* Shared.xcconfig */,
				{I['watchPlistRef']} /* SaathiWatch-Info.plist */,
				{I['phonePlistRef']} /* SaathiPhone-Info.plist */,
			);
			path = Config;
			sourceTree = "<group>";
		}};
		{I['productsGroup']} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{I['phoneProduct']} /* Saathi.app */,
				{I['watchProduct']} /* SaathiWatch.app */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{I['phoneTarget']} /* Saathi */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {I['phoneConfigList']} /* Build configuration list for PBXNativeTarget "Saathi" */;
			buildPhases = (
				{I['phoneSources']} /* Sources */,
				{I['phoneFrameworks']} /* Frameworks */,
				{I['phoneResources']} /* Resources */,
				{I['phoneEmbedWatch']} /* Embed Watch Content */,
			);
			buildRules = (
			);
			dependencies = (
				{I['watchDep']} /* PBXTargetDependency */,
			);
			fileSystemSynchronizedGroups = (
				{I['phoneGroup']} /* SaathiPhone */,
			);
			name = Saathi;
			packageProductDependencies = (
				{I['phoneCoreDep']} /* RecorderCore */,
				{I['phoneWhisperDep']} /* WhisperKit */,
{EXTRA_PRODUCT_DEPS}			);
			productName = Saathi;
			productReference = {I['phoneProduct']} /* Saathi.app */;
			productType = "com.apple.product-type.application";
		}};
		{I['watchTarget']} /* SaathiWatch */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {I['watchConfigList']} /* Build configuration list for PBXNativeTarget "SaathiWatch" */;
			buildPhases = (
				{I['watchSources']} /* Sources */,
				{I['watchFrameworks']} /* Frameworks */,
				{I['watchResources']} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			fileSystemSynchronizedGroups = (
				{I['watchGroup']} /* SaathiWatch */,
			);
			name = SaathiWatch;
			packageProductDependencies = (
				{I['watchCoreDep']} /* RecorderCore */,
			);
			productName = SaathiWatch;
			productReference = {I['watchProduct']} /* SaathiWatch.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{I['project']} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 1600;
				LastUpgradeCheck = 1600;
				TargetAttributes = {{
					{I['phoneTarget']} = {{
						CreatedOnToolsVersion = 16.0;
					}};
					{I['watchTarget']} = {{
						CreatedOnToolsVersion = 16.0;
					}};
				}};
			}};
			buildConfigurationList = {I['projectConfigList']} /* Build configuration list for PBXProject "Saathi" */;
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {I['mainGroup']};
			minimizedProjectReferenceProxies = 1;
			packageReferences = (
				{I['localPkg']} /* XCLocalSwiftPackageReference "RecorderCore" */,
				{I['whisperPkg']} /* XCRemoteSwiftPackageReference "WhisperKit" */,
{EXTRA_PACKAGE_REFS}			);
			preferredProjectObjectVersion = 77;
			productRefGroup = {I['productsGroup']} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{I['phoneTarget']} /* Saathi */,
				{I['watchTarget']} /* SaathiWatch */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{I['phoneResources']} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{I['watchResources']} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{I['phoneSources']} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{I['watchSources']} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
		{I['watchDep']} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {I['watchTarget']} /* SaathiWatch */;
			targetProxy = {I['watchDepProxy']} /* PBXContainerItemProxy */;
		}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
{config(I['projectDebug'], 'Debug', project_debug, base=True)}{config(I['projectRelease'], 'Release', project_release, base=True)}{config(I['phoneDebug'], 'Debug', phone)}{config(I['phoneRelease'], 'Release', phone)}{config(I['watchDebug'], 'Debug', watch)}{config(I['watchRelease'], 'Release', watch)}/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{I['projectConfigList']} /* Build configuration list for PBXProject "Saathi" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{I['projectDebug']} /* Debug */,
				{I['projectRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{I['phoneConfigList']} /* Build configuration list for PBXNativeTarget "Saathi" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{I['phoneDebug']} /* Debug */,
				{I['phoneRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{I['watchConfigList']} /* Build configuration list for PBXNativeTarget "SaathiWatch" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{I['watchDebug']} /* Debug */,
				{I['watchRelease']} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */

/* Begin XCLocalSwiftPackageReference section */
		{I['localPkg']} /* XCLocalSwiftPackageReference "RecorderCore" */ = {{
			isa = XCLocalSwiftPackageReference;
			relativePath = RecorderCore;
		}};
/* End XCLocalSwiftPackageReference section */

/* Begin XCRemoteSwiftPackageReference section */
		{I['whisperPkg']} /* XCRemoteSwiftPackageReference "WhisperKit" */ = {{
			isa = XCRemoteSwiftPackageReference;
			repositoryURL = "https://github.com/argmaxinc/WhisperKit.git";
			requirement = {{
				kind = upToNextMajorVersion;
				minimumVersion = 1.1.1;
			}};
		}};
{EXTRA_REMOTE_PACKAGES}/* End XCRemoteSwiftPackageReference section */

/* Begin XCSwiftPackageProductDependency section */
		{I['phoneCoreDep']} /* RecorderCore */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {I['localPkg']} /* XCLocalSwiftPackageReference "RecorderCore" */;
			productName = RecorderCore;
		}};
		{I['watchCoreDep']} /* RecorderCore */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {I['localPkg']} /* XCLocalSwiftPackageReference "RecorderCore" */;
			productName = RecorderCore;
		}};
		{I['phoneWhisperDep']} /* WhisperKit */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {I['whisperPkg']} /* XCRemoteSwiftPackageReference "WhisperKit" */;
			productName = WhisperKit;
		}};
{EXTRA_PRODUCT_DEPENDENCIES}/* End XCSwiftPackageProductDependency section */
	}};
	rootObject = {I['project']} /* Project object */;
}}
"""
assert len(set(ID.values())) == len(ID)
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
out = os.path.join(root, "Saathi.xcodeproj", "project.pbxproj")
os.makedirs(os.path.dirname(out), exist_ok=True)
open(out, "w").write(text)
print("wrote", out)
