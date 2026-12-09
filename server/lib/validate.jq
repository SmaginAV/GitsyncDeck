def exact($fields): type == "object" and (keys == ($fields | sort));
def text($min; $max): type == "string" and length >= $min and utf8bytelength <= $max
  and (test("[\u0000-\u001f\u007f]") | not);
def uuid: type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
  and . != "00000000-0000-0000-0000-000000000000";
def ref: type == "string" and test("^[a-z0-9][a-z0-9_-]{0,63}$");
def integer($min; $max): type == "number" and floor == . and . >= $min and . <= $max;
def source: (del(.extensionName) | exact(["endpoint","identity","platformVersion","credentialRef"]))
  and (has("extensionName") == false or (.extensionName | type=="string" and test("\\A\\p{L}[\\p{L}\\p{Nd}_]{0,127}\\z")))
  and (.endpoint | text(1;1024)) and (.endpoint | test("^(tcp|http|https)://[^@?#]+$"))
  and (.identity | text(1;128)) and (.platformVersion | text(1;32))
  and (.credentialRef | ref);
def email: text(3;254) and test("^[A-Za-z0-9.!#$%+_~-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$");
def target: (del(.botEmail) | exact(["remote","branch","credentialRef"]))
  and (has("botEmail")==false or (.botEmail|email))
  and (.remote | text(1;1024)) and (.branch | text(1;255)) and (.credentialRef | ref);
def schedule: (.enabled | type == "boolean") and (.unit == "minutes" or .unit == "hours")
  and (.interval | integer(1;525600)) and (.unit != "hours" or .interval <= 8760);
def hex($length): type=="string" and length==$length and test("^[0-9a-f]+$");
def directory: . == "." or (type=="string" and length<=120 and
  test("\\A[\\p{L}\\p{Nd}][\\p{L}\\p{M}\\p{Nd}._-]*(/[\\p{L}\\p{Nd}][\\p{L}\\p{M}\\p{Nd}._-]*)*\\z"));
def author: exact(["name","email"]) and (.name!=null or .email!=null)
  and (.name==null or (.name|text(1;256) and test("\\S") and (test("[<>]")|not)))
  and (.email==null or (.email|email));
def fingerprint: type=="string" and test("^SHA256:[A-Za-z0-9+/]{43}$");
def authors: type=="object" and length<=500 and all(to_entries[]; (.key|text(1;256)) and (.value|author));
.operation as $op | .parameters |
if $op == "doctor" or $op == "profile-list" then exact([])
elif $op == "profile-save" then
  exact(["profileId","name","connectionId","source","target","timeZone"])
  and (.profileId == null or (.profileId | uuid)) and (.name | text(1;240)) and (.name | test("\\S"))
  and (.connectionId | ref) and (.source | source) and (.target | target)
  and (.timeZone | text(1;128))
elif $op == "profile-clone" then
  (del(.gitUsername,.gitToken) | exact(["profileId","endpoint","remote","name","storageName","username","password","branch","authors"]))
  and (.gitUsername==null or (.gitUsername|text(0;256) and test("^[^:[:space:]]*$")))
  and (.gitToken==null or (.gitToken|text(0;4096)))
  and (.profileId|uuid) and (.endpoint|text(1;1024)) and (.remote|text(1;1024))
  and (.name|text(1;240) and test("\\S")) and (.branch|text(1;255))
  and (.storageName|text(1;512) and test("\\S") and test("\\A[\\p{L}\\p{N}_. -]+\\z") and .!="." and .!="..")
  and (.username|text(1;256) and test("\\S")) and (.password|text(0;4096)) and (.authors|authors)
elif $op == "profile-delete" or $op == "run-start" then exact(["profileId"]) and (.profileId | uuid)
elif $op == "run-status" then exact(["profileId","operationId"])
  and (.profileId | uuid) and (.operationId == null or (.operationId | uuid))
elif $op == "run-log" then exact(["profileId","cursor","limit"])
  and (.profileId | uuid) and (.cursor | integer(0;9007199254740991)) and (.limit | integer(1;100))
elif $op == "schedule-set" then exact(["profileId","enabled","interval","unit"])
  and (.profileId | uuid) and schedule
elif $op == "history-read" then exact(["profileId"]) and (.profileId|uuid)
elif $op == "history-inspect" or $op == "history-confirm" then
  exact(["profileId","mode","version","directory","expectedSha","proof"]) and (.profileId|uuid)
  and (.directory|directory) and (.version|integer(0;2147483647))
  and (if .mode=="full" then .version==0 and .expectedSha==null
       elif .mode=="partial" then .version>=2 and .expectedSha==null
       elif .mode=="append" then .version>=1 and ($op!="history-confirm" or (.expectedSha|hex(40)))
       elif .mode=="resume" then (.expectedSha==null or (.expectedSha|hex(40)))
          and ($op!="history-confirm" or (.version>=1 and (.expectedSha|hex(40))))
       else false end)
  and (if $op=="history-confirm" then (.proof|hex(64)) else .proof==null and .expectedSha==null end)
elif $op == "history-authors" then exact(["profileId","authors"]) and (.profileId|uuid)
  and (.authors|authors)
elif $op == "access-status" or $op == "access-database-read" then exact(["profileId"]) and (.profileId|uuid)
elif $op == "access-database-save" then exact(["profileId","endpoint","address","username","password"]) and (.profileId|uuid)
  and (.endpoint|text(1;1024))
  and (.username|text(0;256)) and (.password|text(0;4096)) and (.username!="" or .password=="")
  and ([.username,.password] | all(index("\"")==null and index("\\")==null))
  and (if .address=="" then .username=="" and .password==""
       else (.address|text(3;512) and test("^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?\\\\[\\p{L}\\p{N}._-]+$"))
            and (.address|split("\\")[0]|split(":")|length==1 or (.[1]|tonumber|.>=1 and .<=65535)) end)
elif $op == "access-source-save" then exact(["profileId","endpoint","username","password"]) and (.profileId|uuid)
  and (.endpoint|text(1;1024)) and (.username|text(1;256) and test("\\S"))
  and (.password|text(0;4096))
elif $op == "access-git-save" then exact(["profileId","remote","username","token","caPem","clearCa","fingerprint"])
  and (.profileId|uuid) and (.remote|text(1;1024))
  and (.username==null or (.username|text(1;256) and test("^[^:[:space:]]+$")))
  and (.token==null or (.token|text(1;4096)))
  and ((.username==null)==(.token==null)) and (.clearCa|type=="boolean")
  and (.caPem==null or (.caPem|type=="string" and utf8bytelength<=24576 and
      test("^[-A-Za-z0-9+/=\\n\\r ]+$")))
  and (.clearCa==false or .caPem==null) and (.fingerprint==null or (.fingerprint|fingerprint))
elif $op == "access-git-key" then exact(["profileId","remote"]) and (.profileId|uuid) and (.remote|text(1;1024))
elif $op == "access-check" then exact(["profileId","kind"]) and (.profileId|uuid) and (.kind=="source" or .kind=="git")
elif $op == "source-trial" then exact(["profileId","version"]) and (.profileId|uuid) and (.version|integer(0;2147483647))
else false end
