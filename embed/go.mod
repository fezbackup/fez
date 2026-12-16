module fez

// Rewritten at image build time to whichever go alpine shipped.
go 1.27

godebug (
	// Disable silly multipath TCP default on linux.
	multipathtcp=0
	// Nothing negotiates h2 here; this keeps the code path out entirely.
	http2server=0
	// Data independent timing. Arm64 only, a no-op everywhere else.
	dataindependenttiming=1
)
