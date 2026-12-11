//
//  SCFusionBundle.m
//  StandardCyborgFusion
//

#import <Foundation/Foundation.h>

#import "SCFusionBundle.h"

@implementation SCFusionBundle

+ (NSBundle *)fusionBundle
{
    NSBundle *frameworkBundle = [NSBundle bundleForClass:[self class]];
    NSString *fusionBundlePath = [frameworkBundle pathForResource:@"StandardCyborg_StandardCyborgFusion" ofType:@"bundle"];
    if (fusionBundlePath == nil) {
        fusionBundlePath = [[NSBundle mainBundle] pathForResource:@"StandardCyborg_StandardCyborgFusion" ofType:@"bundle"];
    }
    // Easy 3D Scanner: procura também nos demais pacotes carregados (ex.: bundle de testes .xctest)
    if (fusionBundlePath == nil) {
        for (NSBundle *bundle in [[NSBundle allBundles] arrayByAddingObjectsFromArray:[NSBundle allFrameworks]]) {
            fusionBundlePath = [bundle pathForResource:@"StandardCyborg_StandardCyborgFusion" ofType:@"bundle"];
            if (fusionBundlePath != nil) { break; }
        }
    }
    return [NSBundle bundleWithPath:fusionBundlePath];
}

@end
