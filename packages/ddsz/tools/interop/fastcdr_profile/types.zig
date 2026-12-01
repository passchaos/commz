const ddsz = @import("ddsz");
pub const ProfileColor = enum(u32) {
    RED,
    GREEN,
    BLUE,
    pub const xtypes_type_name = "ProfileColor";
};
pub const Attrs = ddsz.Map(ddsz.cdr.Str, u32, 0);
pub const ProfileSample = struct {
    pub const xtypes_type_name = "ProfileSample";
    id: u32,
    colors: []const ProfileColor,
    attrs: Attrs,
    tail: u32,
};
pub const MutableProfileSample = ddsz.MutableNamed(ProfileSample, "MutableProfileSample");
