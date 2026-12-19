const keel = @import("keel");
const Game = @import("game");

comptime {
    keel.exportPlugin(.{
        .name = "game",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Game},
    });
}
