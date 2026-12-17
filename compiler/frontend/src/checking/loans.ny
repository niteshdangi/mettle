import alloc.vec.List

internal copy type PlaceRoot { internal parameter: bool; internal index: usize }

internal type PlacePath { internal root: PlaceRoot; internal fields: List<usize> }

internal copy enum LoanMode { Shared, Reserved, Exclusive }
