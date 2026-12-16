module fez

// Rewritten at image build time to whichever go alpine shipped.
go 1.27

// Disable silly multipath TCP default on linux.
godebug multipathtcp=0
