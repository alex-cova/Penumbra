//! site: annotationValue
//! contains: ADMIN, EDITOR, VIEWER
package com.acme.cases;

import com.acme.model.*;

@interface Paint {
    Role value();
}

@Paint(value = /*|*/)
class SiteAnnotationValue {
}
