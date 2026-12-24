package httpturn

// Typed OpenRouter structural decisions. Embedded structures (state, criteria,
// instructions, provider, trace) are caller supplied JSON text, validated with
// wire.json_parse and re-emitted with sorted keys. A state is one JSON value
// that is a string, an object or an array of strings and image_url parts.

Question_Kind :: enum u8 {
	Noul,
	Choice,
	Score,
	Box,
}

Criterion :: struct {
	key:  string,
	json: string, // JSON text of the criterion
}

Question :: struct {
	key:          string,
	kind:         Question_Kind,
	instructions: string, // JSON text, empty when absent
	yes, no:      string, // noul criteria JSON text, both empty or both set
	choices:      []Criterion, // choice
	scores:       []string, // score criteria JSON texts
}

Asset :: struct {
	key, format, data_base64: string,
}

Decisions_Request :: struct {
	model:           string,
	state:           string, // JSON text
	questions:       []Question,
	assets:          []Asset,
	provider, trace: string, // JSON text, empty when absent
	session_id, user: string,
	family:          Model_Family, // stated by the caller; .Other checks nothing locally
}

Model_Family :: enum u8 {
	Other,
	Perplexity,
	TypeSafeJev,
}

Request_Violation :: enum u8 {
	None,
	MissingRequired,
	InvalidKey,
	Depth,
	InvalidQuestion,
	UnsupportedQuestion,
	InvalidAsset,
	InvalidReference,
	TooLarge,
	InvalidConfig,
	InvalidState,
}

Answer_Violation :: enum u8 {
	None,
	Keys,
	InvalidAnswer,
	Model,
	Metadata,
	Decode,
}

Answer_Kind :: enum u8 {
	Noul,
	Choice,
	Score,
	Box,
	Refusal,
}

Probability :: struct {
	key:   string,
	value: f64,
}

// All strings and slices of a Decision are owned by the allocator given to decide.
Answer :: struct {
	key:               string,
	kind:              Answer_Kind,
	value:             f64, // noul probability or score
	choice:            string,
	confidence:        f64,
	has_confidence:    bool,
	probabilities:     []Probability,
	has_probabilities: bool,
	legend:            []Criterion, // criterion JSON text, sorted keys
	has_legend:        bool,
	top, bottom, left, right: f64,
}

Citation :: struct {
	url, title, content:       string,
	has_title, has_content:    bool,
}

Decision_Usage :: struct {
	input_tokens, output_tokens: u64,
	cost:                        f64,
	has_cost:                    bool,
	is_byok:                     Tri,
}

Decision :: struct {
	id:          string,
	has_id:      bool,
	model:       string, // the full model slug the provider returned
	answers:     []Answer, // in request key order
	usage:       Decision_Usage,
	provider:    string,
	has_provider: bool,
	annotations: []Citation,
}

Decisions_Error_Kind :: enum u8 {
	None,
	InvalidRequest,
	Status, // non-2xx or non-200 head, numeric status preserved
	Protocol, // malformed or invalid response, see answer
	Refused, // valid response with refusals, the decision is returned
	Cancelled,
	Transport, // failure, deadline, revocation or provider error
	OutOfMemory,
}

Decisions_Error :: struct {
	kind:            Decisions_Error_Kind,
	request:         Request_Violation,
	answer:          Answer_Violation,
	status:          u16,
	fault:           Fault, // the settlement cause, never collapsed into unknown
	unknown_outcome: bool,
	retryable:       bool, // always false
}
