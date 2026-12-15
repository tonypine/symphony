# greet (macOS)

The macOS host end-to-end job's fixture repository: `mix deps.get`, `mix test`, and the desktop
suite `xcodebuild test -project App/Hello.xcodeproj -scheme HelloUITests` once
`xcodegen generate --spec App/project.yml` made the project. Hello (the app) and HelloGallery (the
catalog) both show GreetingUI's greeting card; `sh App/build.sh <Hello|HelloGallery>` builds one into
`App/build`. `HelloGallery --entries` lists the card's states and `HelloGallery --shot ...` draws one
with no window, as a QA pass's gallery step asks.
