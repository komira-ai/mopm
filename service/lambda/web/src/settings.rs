//! What a website function learns at cold start (docs/design/tutorial-sign-in.md, section 5): its stage, from
//! Lambda's own `AWS_LAMBDA_FUNCTION_NAME` (`mopm-<stage>-<function>`, a platform-set marker and the only
//! environment variable these functions read), and the stage's settings, the item `stage_settings` of the
//! stage's `config` table, which the stack writes at deploy.
//!
//! The item (key `key`, as every item of that table), as the API stack writes it (`stageSettingsItem` of
//! service/infra/stacks/lib/stage-settings.ts; both sides are held to `tests/fixtures/stage_settings_item.json`):
//!
//! ```json
//! { "key": "stage_settings",
//!   "redirect_uri": "https://mopm.dev/api/v2/auth/web/callback",
//!   "site_origin": "https://mopm.dev",
//!   "require_2fa": true,
//!   "e2b_template_id": "<template id>",
//!   "e2b_domain": "e2b.app",
//!   "sandbox_timeout_s": 1800,
//!   "central_issuer_url": "https://<login service>",
//!   "central_notifications_url": "https://<notification service>",
//!   "central_app_id": "<the stage's app id>",
//!   "central_organization_id": "<its organization's id>",
//!   "central_notifications_app_id": "<the notifications app's id>",
//!   "central_sign_in": "off" }
//! ```
//!
//! Every field is required but `e2b_template_id`, which the stack writes only once the stage's configuration names a
//! template, and the six `central_*` attributes (docs/design/central-login-and-notifications.md, section 2), which
//! the stack writes all together only when the stage's configuration has a `central` block: without them the stage
//! is not hooked in ([`StageSettings::central`] is `None`) and nothing a function does changes. An item that breaks a
//! rule below fails the cold start by name: a wrong setting is a deploy mistake, and no function answers with half of
//! it, so some but not all of the `central_*` attributes, or a `central_sign_in` other than `off` or `on`, is refused.
//! Fields the item has beyond these are ignored, so a newer stack's item still loads.

use std::ffi::OsStr;

pub use mopm_ports::config::ConfigTable;
use mopm_ports::error::{PortError, PortResult};
use serde::Deserialize;
use serde_json::Value;
use thiserror::Error;

/// Lambda's variable naming the function.
pub const FUNCTION_NAME_ENV: &str = "AWS_LAMBDA_FUNCTION_NAME";
/// The key of the settings item in the `config` table.
pub const STAGE_SETTINGS_KEY: &str = "stage_settings";

/// Why a function cannot start.
#[derive(Debug, Error)]
pub enum SetupError {
    #[error("{FUNCTION_NAME_ENV} is not set")]
    FunctionNameMissing,
    #[error("{FUNCTION_NAME_ENV} is not valid UTF-8")]
    FunctionNameNotUnicode,
    #[error("{FUNCTION_NAME_ENV} is {0:?}, not mopm-<stage>-<function>")]
    FunctionNameMalformed(String),
    #[error("the config table has no {STAGE_SETTINGS_KEY} item")]
    StageSettingsMissing,
    #[error("the {STAGE_SETTINGS_KEY} item is not valid: {0}")]
    StageSettingsInvalid(String),
    #[error("the secret {0} does not exist")]
    SecretMissing(String),
    #[error("the secret {0} is empty")]
    SecretEmpty(String),
    #[error("reading {what}: {source}")]
    Port {
        what: String,
        #[source]
        source: PortError,
    },
}

/// A stage's name (`beta`, `gamma`, `prod`): lower-case letters and digits.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stage(String);

impl Stage {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The id of the stage's secret `name`: `mopm/<stage>/<name>`.
    pub fn secret_id(&self, name: &str) -> String {
        format!("mopm/{}/{name}", self.0)
    }

    /// The name of the stage's table `name`: `mopm-<stage>-<name>`.
    pub fn table(&self, name: &str) -> String {
        format!("mopm-{}-{name}", self.0)
    }
}

/// A function's name, `mopm-<stage>-<function>`, read apart.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FunctionName {
    pub stage: Stage,
    /// `web-login`, `web-session`, `tutorial-sandbox`: lower-case words joined by single hyphens.
    pub function: String,
}

fn is_word(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}

/// The function name `value` (the variable's value; `None` when it is not set) read as
/// `mopm-<stage>-<function>`: the stage is one word, the function one or more joined by single hyphens.
pub fn parse_function_name(value: Option<&OsStr>) -> Result<FunctionName, SetupError> {
    let raw = value
        .ok_or(SetupError::FunctionNameMissing)?
        .to_str()
        .ok_or(SetupError::FunctionNameNotUnicode)?;
    let malformed = || SetupError::FunctionNameMalformed(raw.to_string());
    let (stage, function) = raw
        .strip_prefix("mopm-")
        .and_then(|rest| rest.split_once('-'))
        .ok_or_else(malformed)?;
    if !is_word(stage) || !function.split('-').all(is_word) {
        return Err(malformed());
    }
    Ok(FunctionName {
        stage: Stage(stage.to_string()),
        function: function.to_string(),
    })
}

/// [`parse_function_name`] of this process's `AWS_LAMBDA_FUNCTION_NAME`.
pub fn function_name_from_env() -> Result<FunctionName, SetupError> {
    parse_function_name(std::env::var_os(FUNCTION_NAME_ENV).as_deref())
}

/// The stage's settings (the item above).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct StageSettings {
    /// The `redirect_uri` the sign-in sends GitHub, exactly: under `site_origin`.
    pub redirect_uri: String,
    /// The site's origin, `https://<site>` with no path: the exact `Origin` a `POST` must carry and the base
    /// of the callback's redirect.
    pub site_origin: String,
    /// Whether a GitHub account without two-factor authentication is refused at sign-in (the item's `require_2fa`).
    #[serde(rename = "require_2fa")]
    pub require_two_factor: bool,
    /// The E2B template the tutorial's sandboxes start from; `None` until the stage's configuration names one.
    #[serde(default)]
    pub e2b_template_id: Option<String>,
    /// The base domain of a sandbox's address when E2B's answer has none.
    pub e2b_domain: String,
    /// How long E2B keeps a sandbox, in seconds; more than zero (the item's `sandbox_timeout_s`).
    #[serde(rename = "sandbox_timeout_s")]
    pub sandbox_timeout_seconds: u64,
    /// The stage's central services (the six `central_*` attributes); `None` when the item has none of them and the
    /// stage is not hooked in.
    #[serde(skip)]
    pub central: Option<CentralSettings>,
}

/// Whether the stage's sign-in goes through the environment's login service (the item's `central_sign_in`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CentralSignIn {
    Off,
    On,
}

/// How a stage is hooked into its environment's central services: the item's `central_*` attributes, checked.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CentralSettings {
    /// The login service's issuer, an https URL (`central_issuer_url`).
    pub issuer_url: String,
    /// The notification service, an https URL (`central_notifications_url`).
    pub notifications_url: String,
    /// The stage's own app id in the environment's registry (`central_app_id`).
    pub app_id: String,
    /// The id of the organization the stage's app belongs to (`central_organization_id`).
    pub organization_id: String,
    /// The `notifications` app's id, the audience of the stage's service tokens (`central_notifications_app_id`).
    pub notifications_app_id: String,
    pub sign_in: CentralSignIn,
}

/// The item's central attributes: all of them, or none.
const CENTRAL_ATTRIBUTES: [&str; 6] = [
    "central_issuer_url",
    "central_notifications_url",
    "central_app_id",
    "central_organization_id",
    "central_notifications_app_id",
    "central_sign_in",
];

fn bad_central(why: String) -> SetupError {
    SetupError::StageSettingsInvalid(why)
}

/// The string the item holds under `name`, which must be there.
fn central_attribute<'a>(item: &'a Value, name: &str) -> Result<&'a str, SetupError> {
    match item.get(name) {
        None => Err(bad_central(format!(
            "{name} is missing; the central_* attributes are all six or none"
        ))),
        Some(Value::String(s)) => Ok(s),
        Some(_) => Err(bad_central(format!("{name} is not a string"))),
    }
}

/// A DNS label: 1 to 63 lower-case letters, digits and hyphens, with no hyphen at either end.
fn is_label(l: &str) -> bool {
    (1..=63).contains(&l.len())
        && !l.starts_with('-')
        && !l.ends_with('-')
        && l.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// `https://`, a host of two or more labels, then an optional path of printable ASCII without `?` or `#`: no port,
/// user, query or fragment.
fn is_https_url(s: &str) -> bool {
    s.strip_prefix("https://").is_some_and(|rest| {
        let (host, path) = rest.find('/').map_or((rest, ""), |i| rest.split_at(i));
        host.split('.').count() >= 2
            && host.split('.').all(is_label)
            && path
                .bytes()
                .all(|b| (0x21..=0x7e).contains(&b) && b != b'?' && b != b'#')
    })
}

/// A registry id: one or more printable ASCII characters, no space.
fn is_central_id(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| (0x21..=0x7e).contains(&b))
}

impl CentralSettings {
    /// The central settings of `item`: `None` when it has none of the attributes, refused when it has some but not
    /// all, or one of the wrong form.
    fn from_item(item: &Value) -> Result<Option<CentralSettings>, SetupError> {
        if CENTRAL_ATTRIBUTES.iter().all(|a| item.get(a).is_none()) {
            return Ok(None);
        }
        let [issuer, notifications, app, organization, notifications_app, sign_in_name] =
            CENTRAL_ATTRIBUTES;
        let url = |name: &str| -> Result<String, SetupError> {
            let v = central_attribute(item, name)?;
            if is_https_url(v) {
                Ok(v.to_string())
            } else {
                Err(bad_central(format!("{name} is not an https:// URL with a lower-case host and no port, user, query or fragment")))
            }
        };
        let id = |name: &str| -> Result<String, SetupError> {
            let v = central_attribute(item, name)?;
            if is_central_id(v) {
                Ok(v.to_string())
            } else {
                Err(bad_central(format!(
                    "{name} is not printable ASCII with no space"
                )))
            }
        };
        let issuer_url = url(issuer)?;
        let notifications_url = url(notifications)?;
        let app_id = id(app)?;
        let organization_id = id(organization)?;
        let notifications_app_id = id(notifications_app)?;
        let sign_in = match central_attribute(item, sign_in_name)? {
            "off" => CentralSignIn::Off,
            "on" => CentralSignIn::On,
            _ => return Err(bad_central(format!("{sign_in_name} is not off or on"))),
        };
        Ok(Some(CentralSettings {
            issuer_url,
            notifications_url,
            app_id,
            organization_id,
            notifications_app_id,
            sign_in,
        }))
    }
}

fn is_origin(s: &str) -> bool {
    s.strip_prefix("https://").is_some_and(|host| {
        !host.is_empty()
            && host
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
    })
}

impl StageSettings {
    /// The settings in `item`, checked.
    pub fn from_item(item: serde_json::Value) -> Result<StageSettings, SetupError> {
        let central = CentralSettings::from_item(&item);
        let mut s: StageSettings = serde_json::from_value(item)
            .map_err(|e| SetupError::StageSettingsInvalid(e.to_string()))?;
        let invalid = |why: &str| Err(SetupError::StageSettingsInvalid(why.to_string()));
        if !is_origin(&s.site_origin) {
            return invalid("site_origin is not https:// and a lower-case host");
        }
        if !s
            .redirect_uri
            .strip_prefix(&s.site_origin)
            .is_some_and(|path| path.starts_with('/'))
        {
            return invalid("redirect_uri is not a path under site_origin");
        }
        if s.e2b_template_id.as_deref().is_some_and(str::is_empty) || s.e2b_domain.is_empty() {
            return invalid("e2b_template_id and e2b_domain must not be empty");
        }
        if s.sandbox_timeout_seconds == 0 {
            return invalid("sandbox_timeout_seconds must be more than zero");
        }
        s.central = central?;
        Ok(s)
    }

    /// Reads and checks the `stage_settings` item of `table`.
    pub async fn load(table: &impl ConfigTable) -> Result<StageSettings, SetupError> {
        StageSettings::from_lookup(table.get_item(STAGE_SETTINGS_KEY).await)
    }

    /// What [`StageSettings::load`] makes of the table's answer (not generic, so one instantiation covers it).
    fn from_lookup(
        found: PortResult<Option<serde_json::Value>>,
    ) -> Result<StageSettings, SetupError> {
        let item = found
            .map_err(|source| SetupError::Port {
                what: format!("the {STAGE_SETTINGS_KEY} item"),
                source,
            })?
            .ok_or(SetupError::StageSettingsMissing)?;
        StageSettings::from_item(item)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeMap;

    fn os(s: &str) -> Option<&OsStr> {
        Some(OsStr::new(s))
    }

    #[test]
    fn a_function_name_gives_its_stage_and_function() {
        let f = parse_function_name(os("mopm-beta-web-session")).unwrap();
        assert_eq!(f.stage.as_str(), "beta");
        assert_eq!(f.function, "web-session");
        let f = parse_function_name(os("mopm-prod-tutorial-sandbox")).unwrap();
        assert_eq!(
            f,
            FunctionName {
                stage: Stage("prod".to_string()),
                function: "tutorial-sandbox".to_string()
            }
        );
        assert_eq!(
            parse_function_name(os("mopm-gamma2-x"))
                .unwrap()
                .stage
                .as_str(),
            "gamma2"
        );
    }

    #[test]
    fn a_stage_names_its_secrets_and_tables() {
        let stage = parse_function_name(os("mopm-beta-web-login"))
            .unwrap()
            .stage;
        assert_eq!(stage.secret_id("edge-origin"), "mopm/beta/edge-origin");
        assert_eq!(stage.table("config"), "mopm-beta-config");
    }

    #[test]
    fn malformed_function_names_are_refused_by_name() {
        for bad in [
            "",
            "mopm",
            "mopm-",
            "mopm-beta",
            "mopm-beta-",
            "mopm--web-login",
            "mopm-Beta-web-login",
            "mopm-beta-web--login",
            "mopm-beta-web-login-",
            "mopm-beta-Web-login",
            "mopm-beta-web_login",
            "other-beta-web-login",
            " mopm-beta-web-login",
        ] {
            let err = parse_function_name(os(bad)).unwrap_err();
            assert_eq!(
                err.to_string(),
                format!("AWS_LAMBDA_FUNCTION_NAME is {bad:?}, not mopm-<stage>-<function>"),
                "{bad:?}"
            );
        }
    }

    #[test]
    fn an_unset_function_name_is_refused() {
        assert_eq!(
            parse_function_name(None).unwrap_err().to_string(),
            "AWS_LAMBDA_FUNCTION_NAME is not set"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_function_name_that_is_not_utf8_is_refused() {
        use std::os::unix::ffi::OsStrExt;
        let err = parse_function_name(Some(OsStr::from_bytes(b"mopm-beta-\xff"))).unwrap_err();
        assert_eq!(
            err.to_string(),
            "AWS_LAMBDA_FUNCTION_NAME is not valid UTF-8"
        );
    }

    /// The environment read is the parse of the variable's value: whatever this process has (no test sets it).
    #[test]
    fn the_environment_read_parses_the_lambda_variable() {
        let ours = function_name_from_env().map_err(|e| e.to_string());
        let direct = parse_function_name(std::env::var_os("AWS_LAMBDA_FUNCTION_NAME").as_deref())
            .map_err(|e| e.to_string());
        assert_eq!(ours, direct);
    }

    fn item() -> serde_json::Value {
        json!({
            "key": "stage_settings",
            "redirect_uri": "https://beta.mopm.dev/api/v2/auth/web/callback",
            "site_origin": "https://beta.mopm.dev",
            "require_2fa": true,
            "e2b_template_id": "tpl-123",
            "e2b_domain": "e2b.app",
            "sandbox_timeout_s": 1800
        })
    }

    fn table(item: Option<serde_json::Value>) -> BTreeMap<String, serde_json::Value> {
        item.into_iter()
            .map(|i| (STAGE_SETTINGS_KEY.to_string(), i))
            .collect()
    }

    #[tokio::test]
    async fn the_item_loads_into_the_settings() {
        let s = StageSettings::load(&table(Some(item()))).await.unwrap();
        assert_eq!(
            s,
            StageSettings {
                redirect_uri: "https://beta.mopm.dev/api/v2/auth/web/callback".to_string(),
                site_origin: "https://beta.mopm.dev".to_string(),
                require_two_factor: true,
                e2b_template_id: Some("tpl-123".to_string()),
                e2b_domain: "e2b.app".to_string(),
                sandbox_timeout_seconds: 1800,
                central: None,
            }
        );
    }

    #[tokio::test]
    async fn fields_a_newer_stack_adds_are_ignored() {
        let mut i = item();
        i["a_later_setting"] = json!({"nested": [1, 2]});
        assert_eq!(
            StageSettings::load(&table(Some(i)))
                .await
                .unwrap()
                .e2b_domain,
            "e2b.app"
        );
    }

    #[tokio::test]
    async fn a_missing_item_fails_the_start() {
        assert_eq!(
            StageSettings::load(&table(None))
                .await
                .unwrap_err()
                .to_string(),
            "the config table has no stage_settings item"
        );
    }

    struct Broken;

    impl ConfigTable for Broken {
        async fn get_item(&self, _: &str) -> PortResult<Option<serde_json::Value>> {
            Err(PortError::fault("throttled"))
        }
    }

    #[tokio::test]
    async fn a_table_that_fails_fails_the_start_naming_the_item() {
        let err = StageSettings::load(&Broken).await.unwrap_err();
        assert_eq!(
            err.to_string(),
            "reading the stage_settings item: infrastructure fault: throttled"
        );
        assert!(std::error::Error::source(&err).is_some());
    }

    fn refused(i: serde_json::Value) -> String {
        StageSettings::from_item(i).unwrap_err().to_string()
    }

    #[test]
    fn each_missing_or_mistyped_field_is_refused() {
        for field in [
            "redirect_uri",
            "site_origin",
            "require_2fa",
            "e2b_domain",
            "sandbox_timeout_s",
        ] {
            let mut i = item();
            i.as_object_mut().unwrap().remove(field);
            assert_eq!(
                refused(i),
                format!("the stage_settings item is not valid: missing field `{field}`")
            );
        }
        let mut i = item();
        i["require_2fa"] = json!("true");
        assert!(refused(i).starts_with("the stage_settings item is not valid: invalid type: string \"true\", expected a boolean"));
        let mut i = item();
        i["sandbox_timeout_s"] = json!(-1);
        assert!(refused(i)
            .starts_with("the stage_settings item is not valid: invalid value: integer `-1`"));
    }

    #[test]
    fn a_site_origin_that_is_not_https_and_a_bare_lower_case_host_is_refused() {
        for bad in [
            "http://beta.mopm.dev",
            "https://",
            "https://beta.mopm.dev/",
            "https://Beta.mopm.dev",
            "https://beta.mopm.dev:443",
            "beta.mopm.dev",
        ] {
            let mut i = item();
            i["site_origin"] = json!(bad);
            i["redirect_uri"] = json!(format!("{bad}/api/v2/auth/web/callback"));
            assert_eq!(refused(i), "the stage_settings item is not valid: site_origin is not https:// and a lower-case host", "{bad}");
        }
    }

    #[test]
    fn a_redirect_uri_outside_the_site_origin_is_refused() {
        for bad in [
            "https://api.beta.mopm.dev/api/v2/auth/web/callback",
            "https://beta.mopm.dev.evil/cb",
            "https://beta.mopm.dev",
            "https://beta.mopm.devx/cb",
        ] {
            let mut i = item();
            i["redirect_uri"] = json!(bad);
            assert_eq!(refused(i), "the stage_settings item is not valid: redirect_uri is not a path under site_origin", "{bad}");
        }
    }

    #[test]
    fn empty_e2b_settings_and_a_zero_timeout_are_refused() {
        for field in ["e2b_template_id", "e2b_domain"] {
            let mut i = item();
            i[field] = json!("");
            assert_eq!(refused(i), "the stage_settings item is not valid: e2b_template_id and e2b_domain must not be empty", "{field}");
        }
        let mut i = item();
        i["sandbox_timeout_s"] = json!(0);
        assert_eq!(
            refused(i),
            "the stage_settings item is not valid: sandbox_timeout_seconds must be more than zero"
        );
        let mut i = item();
        i["sandbox_timeout_s"] = json!(1);
        assert_eq!(
            StageSettings::from_item(i).unwrap().sandbox_timeout_seconds,
            1
        );
    }

    #[tokio::test]
    async fn an_item_without_a_template_id_loads_with_none() {
        let mut i = item();
        i.as_object_mut().unwrap().remove("e2b_template_id");
        assert_eq!(
            StageSettings::load(&table(Some(i)))
                .await
                .unwrap()
                .e2b_template_id,
            None
        );
    }

    /// The item names of an earlier draft of this module are not the stack's: an item that has only those is
    /// refused by the stack's name, not read.
    #[test]
    fn the_long_field_names_are_not_the_items() {
        let mut i = item();
        let m = i.as_object_mut().unwrap();
        let v = m.remove("require_2fa").unwrap();
        m.insert("require_two_factor".into(), v);
        assert_eq!(
            refused(i),
            "the stage_settings item is not valid: missing field `require_2fa`"
        );
        let mut i = item();
        let m = i.as_object_mut().unwrap();
        let v = m.remove("sandbox_timeout_s").unwrap();
        m.insert("sandbox_timeout_seconds".into(), v);
        assert_eq!(
            refused(i),
            "the stage_settings item is not valid: missing field `sandbox_timeout_s`"
        );
    }

    #[test]
    fn a_site_origin_with_digits_and_hyphens_is_an_origin() {
        let mut i = item();
        i["site_origin"] = json!("https://pr-12.beta.mopm.dev");
        i["redirect_uri"] = json!("https://pr-12.beta.mopm.dev/api/v2/auth/web/callback");
        assert_eq!(
            StageSettings::from_item(i).unwrap().site_origin,
            "https://pr-12.beta.mopm.dev"
        );
    }
    /// The six central attributes of a stage that is hooked in, sign-in on.
    fn central() -> serde_json::Value {
        json!({
            "central_issuer_url": "https://login.example.com",
            "central_notifications_url": "https://notify.example.com/v1",
            "central_app_id": "app_mopm-beta",
            "central_organization_id": "org_0123",
            "central_notifications_app_id": "app_notifications",
            "central_sign_in": "on"
        })
    }

    fn with_central() -> serde_json::Value {
        let mut i = item();
        for (k, v) in central().as_object().unwrap() {
            i[k] = v.clone();
        }
        i
    }

    const CENTRAL_ATTRIBUTES: [&str; 6] = [
        "central_issuer_url",
        "central_notifications_url",
        "central_app_id",
        "central_organization_id",
        "central_notifications_app_id",
        "central_sign_in",
    ];

    #[tokio::test]
    async fn an_item_without_central_attributes_is_not_hooked_in() {
        let s = StageSettings::load(&table(Some(item()))).await.unwrap();
        assert_eq!(s.central, None);
    }

    #[tokio::test]
    async fn a_full_central_block_loads_into_typed_values() {
        let s = StageSettings::load(&table(Some(with_central())))
            .await
            .unwrap();
        assert_eq!(
            s.central,
            Some(CentralSettings {
                issuer_url: "https://login.example.com".to_string(),
                notifications_url: "https://notify.example.com/v1".to_string(),
                app_id: "app_mopm-beta".to_string(),
                organization_id: "org_0123".to_string(),
                notifications_app_id: "app_notifications".to_string(),
                sign_in: CentralSignIn::On,
            })
        );
        let mut i = with_central();
        i["central_sign_in"] = json!("off");
        assert_eq!(
            StageSettings::from_item(i)
                .unwrap()
                .central
                .unwrap()
                .sign_in,
            CentralSignIn::Off
        );
    }

    #[test]
    fn a_partial_central_block_is_refused_naming_the_missing_attribute() {
        for missing in CENTRAL_ATTRIBUTES {
            let mut i = with_central();
            i.as_object_mut().unwrap().remove(missing);
            assert_eq!(
                refused(i),
                format!("the stage_settings item is not valid: {missing} is missing; the central_* attributes are all six or none"),
                "{missing}"
            );
        }
        // One alone is as partial as five.
        let mut i = item();
        i["central_sign_in"] = json!("off");
        assert_eq!(
            refused(i),
            "the stage_settings item is not valid: central_issuer_url is missing; the central_* attributes are all six or none"
        );
    }

    #[test]
    fn a_central_attribute_that_is_not_a_string_is_refused() {
        for attribute in CENTRAL_ATTRIBUTES {
            for bad in [
                json!(1),
                json!(true),
                json!(null),
                json!(["x"]),
                json!({"S": "x"}),
            ] {
                let mut i = with_central();
                i[attribute] = bad.clone();
                assert_eq!(
                    refused(i),
                    format!("the stage_settings item is not valid: {attribute} is not a string"),
                    "{attribute} {bad}"
                );
            }
        }
    }

    #[test]
    fn a_sign_in_other_than_off_or_on_is_refused() {
        for bad in ["", "On", "OFF", "true", "yes", "enabled", " on"] {
            let mut i = with_central();
            i["central_sign_in"] = json!(bad);
            assert_eq!(
                refused(i),
                "the stage_settings item is not valid: central_sign_in is not off or on",
                "{bad:?}"
            );
        }
    }

    #[test]
    fn a_central_url_that_is_not_https_and_a_lower_case_host_is_refused() {
        // A label of 64 characters is one too long.
        let long_label = format!("https://{}.example.com", "a".repeat(64));
        for attribute in ["central_issuer_url", "central_notifications_url"] {
            for bad in [
                "",
                "http://login.example.com",
                "https://",
                "https://login",
                "https://Login.example.com",
                "https://login.example.com:8443",
                "https://u@login.example.com",
                "https://login.example.com/a?b",
                "https://login.example.com/#x",
                "https://login.example.com/a b",
                "https://-login.example.com",
                "https://login-.example.com",
                "https://login..example.com",
                "https://.login.example.com",
                "https://login.example.com.",
                long_label.as_str(),
                "login.example.com",
            ] {
                let mut i = with_central();
                i[attribute] = json!(bad);
                assert_eq!(
                    refused(i),
                    format!("the stage_settings item is not valid: {attribute} is not an https:// URL with a lower-case host and no port, user, query or fragment"),
                    "{attribute} {bad:?}"
                );
            }
            for good in [
                "https://pr-12.login.example.com/realms/a_b-1/".to_string(),
                format!("https://{}.example.com", "a".repeat(63)),
            ] {
                let mut i = with_central();
                i[attribute] = json!(good);
                assert!(StageSettings::from_item(i).is_ok(), "{attribute} {good}");
            }
        }
    }

    #[test]
    fn a_central_id_that_is_empty_or_has_a_space_is_refused() {
        for attribute in [
            "central_app_id",
            "central_organization_id",
            "central_notifications_app_id",
        ] {
            for bad in ["", "a b", " a", "a\n", "caf\u{e9}"] {
                let mut i = with_central();
                i[attribute] = json!(bad);
                assert_eq!(
                    refused(i),
                    format!("the stage_settings item is not valid: {attribute} is not printable ASCII with no space"),
                    "{attribute} {bad:?}"
                );
            }
        }
    }

    #[test]
    fn other_attributes_a_newer_stack_adds_next_to_central_are_ignored() {
        let mut i = with_central();
        i["central_relay_url"] = json!(["not", "read"]);
        assert!(StageSettings::from_item(i).unwrap().central.is_some());
    }
}
