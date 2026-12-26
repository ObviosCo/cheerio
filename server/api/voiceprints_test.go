package api

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strings"
	"testing"

	"github.com/ObviosCo/cheerio/server/store"
)

func encodedVector(size int, value float64) string {
	var vector []byte
	for range size {
		vector = binary.LittleEndian.AppendUint32(vector, math.Float32bits(float32(value)))
	}
	return base64.StdEncoding.EncodeToString(vector)
}

func printBody(model, vector, rest string) string {
	return fmt.Sprintf(`{"model":%q,"vector":%q,%s}`, model, vector, rest)
}

func TestVoiceprintValidation(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	good := encodedVector(256, 0.5)
	for path, agreed := range map[string]string{
		"voiceprints/me":                     `"consent":true,"personVersion":1`,
		"guests/" + testUUID + "/voiceprint": `"guestAgreed":true,"version":1`,
	} {
		for _, body := range []string{
			printBody("", good, agreed), printBody("Model 1", good, agreed), printBody(strings.Repeat("a", 101), good, agreed),
			printBody("model-1", "", agreed), printBody("model-1", "!!", agreed), printBody("model-1", "AAAA", agreed),
			printBody("model-1", encodedVector(31, 1), agreed), printBody("model-1", encodedVector(2049, 1), agreed),
			printBody("model-1", encodedVector(256, 0), agreed), printBody("model-1", encodedVector(256, math.NaN()), agreed),
			printBody("model-1", encodedVector(256, math.Inf(1)), agreed),
			printBody("model-1", good, strings.Replace(agreed, "true", "false", 1)),
			printBody("model-1", good, strings.Split(agreed, ",")[0]), printBody("model-1", good, strings.Split(agreed, ",")[1]),
			printBody("model-1", good, agreed+`,"pcm":""`),
			// Converting never records a new consent.
			printBody("model-1", good, agreed+`,"replaces":"`+testUUID+`"`), printBody("model-1", good, `"replaces":"mine"`),
		} {
			request(t, server, owner, "PUT", path, body, 400)
		}
		request(t, server, owner, "PUT", path, strings.Repeat(" ", (32<<10)+1), 413)
	}
	request(t, server, owner, "PUT", "guests/me/voiceprint", printBody("model-1", good, `"guestAgreed":true,"version":1`), 404)
	if len(repo.calls) != 0 {
		t.Fatalf("invalid voiceprint reached storage: %v", repo.calls)
	}
}

func TestVoiceprintSharingAndConversion(t *testing.T) {
	repo := &fakeRepository{}
	server := testRoutes(repo, testIdentity)
	vector := encodedVector(256, 0.5)
	if w := request(t, server, owner, "GET", "voiceprints", "", 200); !strings.Contains(w.Body.String(), `"voiceprints":[]`) {
		t.Fatalf("empty list: %s", w.Body)
	}
	lower := strings.ToLower(testUUID)
	guest := "guests/" + lower + "/voiceprint"
	request(t, server, owner, "PUT", "voiceprints/me", printBody("model-1", vector, `"consent":true,"personVersion":1`), 200)
	request(t, server, owner, "PUT", "voiceprints/me", printBody("model-1", vector, `"replaces":"`+lower+`"`), 200)
	request(t, server, owner, "PUT", guest, printBody("model-1", vector, `"guestAgreed":true,"version":1,"agreedInMeeting":"`+lower+`"`), 200)
	request(t, server, owner, "PUT", guest, printBody("model-1", vector, `"replaces":"`+lower+`"`), 200)
	if want := []string{"print", "replace " + testUUID, "guest print " + testUUID, "convert " + testUUID}; !slices.Equal(repo.calls, want) {
		t.Fatalf("got %v, want %v", repo.calls, want)
	}
	if repo.agreed == nil || *repo.agreed != testUUID {
		t.Fatal("lost the meeting where the guest agreed")
	}
	var list struct {
		Voiceprints []struct {
			ID, Name, SharedAt, Model, Vector string
			Mine                              bool
		}
	}
	if err := json.Unmarshal(request(t, server, owner, "GET", "voiceprints", "", 200).Body.Bytes(), &list); err != nil || len(list.Voiceprints) != 1 {
		t.Fatalf("list: %+v %v", list, err)
	}
	if got := list.Voiceprints[0]; got.ID != testUUID || got.Model != "model-1" || got.Vector != vector || !got.Mine || got.SharedAt != testTime {
		t.Fatalf("wire format: %+v", got)
	}
	repo.fail = store.ErrVoiceprintShared
	w := request(t, server, owner, "PUT", "voices/me", voiceBody("Example", true, 5*store.PCMBytesPerSecond), 409)
	if !strings.Contains(w.Body.String(), "update Cheerio") {
		t.Fatalf("unhelpful refusal: %s", w.Body)
	}
}
