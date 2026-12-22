# Icon Composer Source (`AppIcon.icon`)

This bundle wraps the Ocean Drive (Concept A) artwork in Apple's Icon Composer `.icon` format (Light, Dark, and Tinted specializations with Liquid Glass enabled).

It lives outside `Apple/App/` so it does not conflict with `AppIcon.appiconset` during `actool` compilation. To adopt it as the live app icon after tuning glass/parallax layers in **Icon Composer.app**, move `AppIcon.icon` into `Apple/App/` and remove `Apple/App/Assets.xcassets/AppIcon.appiconset`.
