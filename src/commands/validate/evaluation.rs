use jsonschema::{ValidationError, error::ValidationErrorKind, paths::Location};
use serde::{Deserialize, Deserializer};

#[cfg(not(test))]
use log::debug;

#[cfg(test)]
use std::eprintln as debug;

#[derive(Debug, Clone, Deserialize)]
pub struct EvaluationList {
    pub details: Vec<EvaluationDetail>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EvaluationDetail {
    pub valid: bool,

    #[serde(deserialize_with = "location")]
    pub instance_location: Location,

    #[serde(deserialize_with = "location")]
    pub schema_location: Location,

    #[serde(deserialize_with = "location")]
    pub evaluation_path: Location,
}

fn location<'de, D>(des: D) -> Result<Location, D::Error>
where
    D: Deserializer<'de>,
{
    let val = String::deserialize(des)?;
    let mut split = val.split('/');
    split.next();
    Ok(split.fold(Location::new(), |loc, seg| loc.join(seg)))
}

impl EvaluationList {
    pub fn all_errs<'slice, 'error>(
        &self,
        err: &'slice ValidationError<'error>,
    ) -> Vec<&'slice ValidationError<'error>> {
        match err.kind() {
            ValidationErrorKind::OneOfNotValid { context }
            | ValidationErrorKind::AnyOf { context } => {
                let indexes = self.find_closest_indexes(context, err);
                if indexes.is_empty() {
                    // No branch is clearly the closest match, so report the
                    // error itself instead of every branch's errors
                    return vec![err];
                }
                indexes
                    .into_iter()
                    .flat_map(|index| {
                        let errs = &context[index];

                        errs.iter().flat_map(|err| self.all_errs(err))
                    })
                    .collect()
            }
            _ => vec![err],
        }
    }

    fn find_closest_indexes(
        &self,
        context: &Vec<Vec<ValidationError<'_>>>,
        parent: &ValidationError,
    ) -> Vec<usize> {
        // We must only enter this function if
        assert!(
            matches!(
                parent.kind(),
                ValidationErrorKind::AnyOf { .. } | ValidationErrorKind::OneOfNotValid { .. }
            ),
            "Must be evaluating anyOf or oneOf"
        );

        // Score each alternative by how much of the instance matched underneath
        // it, following the yaml-language-server comparison: branches whose
        // `const` discriminators matched win, then branches with more valid
        // evaluation details, then branches with more details overall. Only the
        // errors of the best matching branches are kept.
        let mut best_score: Option<(usize, usize, usize)> = None;
        let mut indexes = Vec::with_capacity(context.len());
        for (index, _errs) in context.iter().enumerate() {
            let eval_path = parent.evaluation_path().join(index);
            let details = self.matching_details(&eval_path, parent.instance_path());
            let total = details.len();
            let valid = details.iter().filter(|detail| detail.valid).count();
            let const_matches = details
                .iter()
                .filter(|detail| {
                    detail.valid && detail.evaluation_path.as_str().ends_with("/const")
                })
                .count();

            debug!("Instance path: {}", parent.instance_path());
            debug!("Eval path: {eval_path}");
            debug!("Total detail count: {total}");
            debug!("Valid detail count: {valid}");
            debug!("Const match count: {const_matches}");

            // Keep every branch tying at the best score
            let score = (const_matches, valid, total);
            match best_score {
                None => {
                    best_score = Some(score);
                    indexes.push(index);
                }
                Some(best) if score == best => indexes.push(index),
                Some(best) if score > best => {
                    best_score = Some(score);
                    indexes.clear();
                    indexes.push(index);
                }
                _ => {}
            }
        }

        debug!(
            "Found best for {} at {} with indexes {indexes:?}",
            parent.evaluation_path(),
            parent.instance_path()
        );

        // For anyOf, every tied branch is a valid alternative to report. For
        // oneOf, a tie means no branch clearly matched, so return nothing and
        // let the caller report the parent error instead.
        if matches!(parent.kind(), ValidationErrorKind::OneOfNotValid { .. }) && indexes.len() > 1 {
            return Vec::new();
        }

        indexes
    }

    fn matching_details(
        &self,
        evaluation_path: &Location,
        instance_path: &Location,
    ) -> Vec<&EvaluationDetail> {
        self.details
            .iter()
            .filter(|detail| {
                is_under(&detail.evaluation_path, evaluation_path)
                    && is_under(&detail.instance_location, instance_path)
            })
            .collect()
    }
}

/// Whether `path` is `ancestor` itself or located below it, comparing whole
/// path segments so that e.g. `/modules/1` does not match `/modules/10`
fn is_under(path: &Location, ancestor: &Location) -> bool {
    let path = path.as_str();
    let ancestor = ancestor.as_str();
    ancestor.is_empty()
        || path == ancestor
        || path
            .strip_prefix(ancestor)
            .is_some_and(|rest| rest.starts_with('/'))
}
