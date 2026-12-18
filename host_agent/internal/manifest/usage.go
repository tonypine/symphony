package manifest

// Usage is what the services of the host's environments use, keyed "project/service". CPU is a share of all the host's
// processors (100 is a full host), and memory is use less the file cache. A figure that could not be read is left out,
// never 0.
type Usage struct {
	Now map[string]ServiceUsage `json:"now"`
	// StorageMB is the disk used under the volumes of each service that has any.
	StorageMB map[string]int `json:"storage_mb"`
	// Buckets are the quarter hours no accepted report held yet, and always the one that runs, oldest first.
	Buckets []UsageBucket `json:"buckets"`
}

// ServiceUsage is what a service uses now. LimitMB is its container's memory limit, left out for one with none.
type ServiceUsage struct {
	CPUPercent *float64 `json:"cpu_percent,omitempty"`
	MemoryMB   int      `json:"memory_mb"`
	LimitMB    int      `json:"limit_mb,omitempty"`
}

// UsageBucket is one quarter hour, which began SecondsAgo before the report.
type UsageBucket struct {
	SecondsAgo int                           `json:"seconds_ago"`
	Services   map[string]BucketServiceUsage `json:"services"`
}

// BucketServiceUsage is what a service used in a quarter hour. CPUPercent is nil when only its memory was read.
type BucketServiceUsage struct {
	CPUPercent *UsageRange `json:"cpu,omitempty"`
	MemoryMB   UsageRange  `json:"memory_mb"`
}

// UsageRange is the last and the highest reading of a figure, the highest made HighestSecondsAgo before the report.
type UsageRange struct {
	Last              float64 `json:"last"`
	Highest           float64 `json:"highest"`
	HighestSecondsAgo int     `json:"highest_seconds_ago"`
}
