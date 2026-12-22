import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.junit.Test;

public class ReleaseConfigTest {

    private static Map<String, String> complete() {
        Map<String, String> values = new HashMap<>();
        ReleaseConfig.REQUIRED.forEach(name -> values.put(name, "value-of-" + name));
        return values;
    }

    @Test
    public void aCompleteReleaseHasNoProblem() {
        List<String> missing = ReleaseConfig.missing(complete()::get);
        assertTrue(missing.isEmpty());
        assertNull(ReleaseConfig.problem(missing, false));
    }

    @Test
    public void eachRequiredValueStopsTheReleaseByItself() {
        for (String name : ReleaseConfig.REQUIRED) {
            for (String bad : new String[] {null, "", "  "}) {
                Map<String, String> values = complete();
                values.put(name, bad);
                List<String> missing = ReleaseConfig.missing(values::get);
                assertEquals(List.of(name), missing);

                String problem = ReleaseConfig.problem(missing, false);
                assertTrue(problem, problem.contains(name));
                assertFalse("a value leaked: " + problem, problem.contains("value-of-"));
            }
        }
    }

    @Test
    public void placeholdersCountAsMissing() {
        Map<String, String> values = complete();
        values.put("SUPABASE_URL", ReleaseConfig.PLACEHOLDER_SUPABASE_URL);
        values.put("SUPABASE_ANON_KEY", ReleaseConfig.PLACEHOLDER_SUPABASE_ANON_KEY);
        assertEquals(List.of("SUPABASE_URL", "SUPABASE_ANON_KEY"), ReleaseConfig.missing(values::get));
    }

    @Test
    public void everyFlavoursReleaseIsChecked() {
        for (String flavour : new String[] {"", "Full", "Receiver"}) {
            for (String task : new String[] {
                "minify" + flavour + "ReleaseWithR8", "package" + flavour + "Release",
                "package" + flavour + "ReleaseBundle", "package" + flavour + "ReleaseUniversalApk"
            }) {
                assertTrue(task, ReleaseConfig.packagesRelease(task));
            }
        }
        for (String task : new String[] {
            "packageReceiverDebug", "compileReceiverReleaseKotlin", "testReceiverReleaseUnitTest",
            "packageReceiverReleaseResources"
        }) {
            assertFalse(task, ReleaseConfig.packagesRelease(task));
        }
    }

    @Test
    public void onlyAnExplicitTestReleaseGoesWithoutThem() {
        List<String> missing = ReleaseConfig.missing(name -> null);
        assertEquals(ReleaseConfig.REQUIRED, missing);
        assertNull(ReleaseConfig.problem(missing, true));
    }
}
